import Foundation
import ReticleHostShared
import ReticleProtocol

/// The system channel driven from the Mac, with nothing on the device.
///
/// A CoreDevice tunnel gives the host what the runner had to be a UI test for:
/// a HID connection backboardd routes into ANY process (touch, Home), and the
/// device's own cross-process accessibility tree (remoteAX). Each call spawns
/// `reticle-device` (Rust, over the MIT `idevice` crate), which forwards to a
/// resident session it keeps per device (tunnel, media stream and HID
/// connections held open; ~50 ms a tap instead of ~2 s, and no virtual HID
/// services created per tap). Nothing is installed on the device and there is
/// no automation-session lock. The runner stays behind `--via runner`.
///
/// What the device reports is NOT what XCUITest reports, and the results say so:
/// - The tree holds only what is in front. With a system modal up, SpringBoard's
///   tree holds the modal's texts and buttons and nothing else. There is no alert
///   element (measured on iOS 27.0.1). So `overlay` means "SpringBoard is in
///   front and it is not the home screen".
/// - There is no hit test, so `isHittable` is always false and is named in
///   `unreadable`.
public struct IosHostSystemChannel: Sendable {

    public static let channelName = "system-host"
    static let springboard = "com.apple.springboard"

    public let udid: String
    let tool: String

    public static func make(udid: String) async throws -> IosHostSystemChannel {
        if await Simctl.isSimulator(udid) {
            throw HelperError(
                "the system channel is a REAL-DEVICE capability and \(udid) is a simulator. "
                + "On a simulator `act tap` already reaches a system alert and `ui screenshot` shows it"
            )
        }
        guard let tool = resolveDeviceTool() else {
            throw HelperError(
                "reticle-device is missing: it ships beside reticle-host in a release; from source build it with "
                + "`cargo build --release --manifest-path reticle-device/Cargo.toml`, or set RETICLE_DEVICE. "
                + "`--via runner` uses the XCUITest runner instead"
            )
        }
        return IosHostSystemChannel(udid: udid, tool: tool)
    }

    // MARK: - Status

    public func status() -> String {
        guard let probe = try? call(["probe"]),
              let services = probe["services"] as? [String: Bool] else {
            return "system: unavailable channel=host device=\(udid)\n"
                + "  no CoreDevice tunnel: is the device attached over USB, unlocked, trusted and in developer mode?"
        }
        let missing = services.filter { !$0.value }.keys.sorted()
        guard missing.isEmpty else {
            return "system: unavailable channel=host device=\(udid) missing=[\(missing.joined(separator: ", "))]\n"
                + "  the developer disk image provides these: attach the device to Xcode once to mount it"
        }
        return "system: ready channel=host device=\(udid) (nothing to install on the device)"
    }

    /// End the device's resident session; the next command starts a new one.
    public func stop() throws -> String {
        let stopped = try call(["stop"])["stopped"] as? Bool ?? false
        return stopped ? "system stopped: the resident session for \(udid) ended"
                       : "system stopped: nothing was running for \(udid)"
    }

    // MARK: - Reading

    public func overlay() throws -> SystemObservation {
        try readTree().overlay()
    }

    public func tree(target: SystemReadTarget) throws -> SystemObservation {
        let tree = try readTree()
        switch target {
        case .topmostOverlay: return tree.overlay()
        case .home: return try tree.front(named: Self.springboard)
        case .app(let bundle): return try tree.front(named: bundle)
        }
    }

    // MARK: - Driving

    public func tap(label: String) throws -> SystemActionResult {
        let before = try readTree()
        let via = "label:\(label)"
        guard before.frontBundle == Self.springboard else {
            return SystemActionResult(
                dispatched: false, targetProcess: Self.springboard, via: via,
                refusal: "no system layer is in front (\(before.frontBundle ?? "an unidentified app") is); "
                    + "a label inside the app is `act tap`'s job"
            )
        }
        let buttons = before.frontButtons()
        guard let hit = buttons.first(where: { $0.label == label }) else {
            return SystemActionResult(
                dispatched: false, targetProcess: Self.springboard, via: via,
                refusal: "no control with that label is on the system layer right now",
                available: buttons.compactMap(\.label)
            )
        }
        guard let frame = hit.frame else {
            return SystemActionResult(
                dispatched: false, targetProcess: Self.springboard, via: via,
                refusal: hit.pid.map { "that control belongs to another process (pid \($0)), whose frames are not screen coordinates" }
                    ?? "that control has no frame"
            )
        }
        return try tap(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2, before: before, via: via)
    }

    public func tap(x: Double, y: Double) throws -> SystemActionResult {
        try tap(x: x, y: y, before: try readTree(), via: "point:\(Int(x)),\(Int(y))")
    }

    private func tap(x: Double, y: Double, before: HostAXTree, via: String) throws -> SystemActionResult {
        try dispatch(points: [(x, y)], before: before, via: via) { ["tap"] + $0 }
    }

    /// One finger from `from` to `to`: down, held `holdMs` (0 for a swipe), moved
    /// over `durationMs` with a report every 16 ms, and lifted. A swipe that
    /// starts on the screen's top edge is what pulls down Notification Center
    /// (left of the notch) and Control Center (right of it); a hold first is what
    /// makes it a drag — measured on iOS 27.0.1, a 500 ms hold on a home-screen
    /// icon opens its menu and a longer move then picks it up, where the same
    /// path without the hold read as a tap.
    public func swipe(from: (x: Double, y: Double), to: (x: Double, y: Double), durationMs: Int, holdMs: Int,
                      gesture: String) throws -> SystemActionResult {
        let via = "\(gesture):\(Int(from.x)),\(Int(from.y))->\(Int(to.x)),\(Int(to.y))"
        return try dispatch(points: [from, to], before: try readTree(), via: via) {
            ["swipe"] + $0 + [String(durationMs), String(holdMs)]
        }
    }

    /// Place `points` on the screen `before` was read from, send what `request`
    /// builds from them (digitizer units, x then y), and compare a read after.
    private func dispatch(points: [(x: Double, y: Double)], before: HostAXTree, via: String,
                          request: ([String]) -> [String]) throws -> SystemActionResult {
        guard let screen = before.screenSize else {
            throw HelperError("the device reported no screen frame; cannot place a coordinate")
        }
        var units: [String] = []
        for p in points {
            guard let (nx, ny) = HostAXTree.normalize(x: p.x, y: p.y, screen: screen) else {
                return SystemActionResult(
                    dispatched: false, targetProcess: before.frontBundle, via: via,
                    refusal: "coordinate \(Int(p.x)),\(Int(p.y)) is outside the \(Int(screen.width))x\(Int(screen.height)) screen"
                )
            }
            units += [String(nx), String(ny)]
        }
        _ = try call(request(units))
        let after = try readTree()
        return SystemActionResult(
            dispatched: true,
            // Compared, not assumed: a gesture that moved nothing is a real outcome.
            changed: before.signature != after.signature,
            targetProcess: before.frontBundle, via: via
        )
    }

    /// The paste prompt's "allow" button, in the locales it was measured in.
    static let allowPasteLabels: Set<String> = ["Allow Paste", "允许粘贴"]

    /// Type `text` into the focused field of the app in front by pasting it: the
    /// text input path for an app that does not link the agent (with the agent,
    /// `act type` inserts in-process and needs none of this). The user's
    /// pasteboard is saved first and put back afterwards, and the paste prompt
    /// iOS raises for a pasteboard another process wrote is answered. What landed
    /// is read back from the accessibility tree, never assumed.
    public func type(text: String) throws -> HostTypeResult {
        let before = try readTree()
        if before.overlayIsUp {
            let controls = before.frontButtons().compactMap(\.label)
            return HostTypeResult(dispatched: false, refusal: "a system modal is covering the app; answer it first",
                                  available: controls)
        }
        guard let app = before.frontBundle, app != Self.springboard else {
            return HostTypeResult(dispatched: false, refusal: "no app is in front (the home screen is)")
        }
        let save = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-pasteboard-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: save) }

        let pasted = try call(["paste", text, save])
        let saved = pasted["saved"] as? String ?? "unrestorable"
        var result = HostTypeResult(dispatched: true, app: app)
        result.lost = pasted["lost"] as? [String] ?? []
        // Put the user's pasteboard back whatever happens in between.
        let outcome = Result { try answerAndReadBack(text, before: before, into: &result) }
        let restored = (try? call(["pasteboard-restore", saved, pasted["uti"] as? String ?? "-", save])) != nil
        result.pasteboard = !restored ? "restore-failed" : (saved == "unrestorable" ? "cleared" : "restored")
        try outcome.get()
        return result
    }

    private func answerAndReadBack(_ text: String, before: HostAXTree, into result: inout HostTypeResult) throws {
        try Self.answerPastePrompt(
            text, before: before, into: &result,
            read: readTree,
            tap: { _ = try call(["tap", String($0), String($1)]) },
            now: Date.init,
            sleep: { Thread.sleep(forTimeInterval: $0) }
        )
    }

    /// Bounds for answering the paste prompt, measured on iOS 27.0.1 over USB: a
    /// first touch on a freshly raised prompt is sometimes not acted on (it stayed
    /// fully up for 3+ s), while a second one ~1.2 s later took it down and the app
    /// was back in front on the next read. A walk read takes 40–190 ms.
    static let promptRetapAfter: TimeInterval = 1.0
    static let promptMaxTaps = 3
    static let promptDeadline: TimeInterval = 8
    static let promptPoll: TimeInterval = 0.15

    /// Answer the paste prompt if it is up, then wait until it is GONE and the app
    /// that was typed into is back in front, and only then read the field back.
    /// Reading earlier compares the app against SpringBoard (`app-changed`), and
    /// restoring the pasteboard earlier pulls the text out from under a paste that
    /// is still pending. A prompt that stays up is tapped again, a bounded number
    /// of times; whatever is on screen when the bound runs out is reported as is.
    static func answerPastePrompt(
        _ text: String, before: HostAXTree, into result: inout HostTypeResult,
        read: () throws -> HostAXTree, tap: (Int, Int) throws -> Void,
        now: () -> Date, sleep: (TimeInterval) -> Void
    ) throws {
        let start = now()
        var lastTap: Date?
        var after = try read()
        while true {
            let elapsed = now().timeIntervalSince(start)
            if after.overlayIsUp {
                let buttons = after.frontButtons()
                if let allow = buttons.first(where: { allowPasteLabels.contains($0.label ?? "") }),
                   let f = allow.frame, let screen = after.screenSize,
                   let (nx, ny) = HostAXTree.normalize(x: f.x + f.width / 2, y: f.y + f.height / 2, screen: screen) {
                    let due = lastTap.map { now().timeIntervalSince($0) >= promptRetapAfter } ?? true
                    if due && result.promptTaps < promptMaxTaps {
                        try tap(nx, ny)
                        result.prompt = allow.label
                        result.promptTaps += 1
                        lastTap = now()
                    } else if elapsed >= promptDeadline {
                        result.promptStillUp = true
                        result.refusal = "the paste prompt was still up \(Int(promptDeadline)) s in, "
                            + "after \(result.promptTaps) taps on it"
                        result.available = buttons.compactMap(\.label)
                        return
                    }
                } else if !buttons.isEmpty || elapsed >= promptDeadline {
                    // A modal with no controls is the prompt coming or going; one
                    // with OTHER controls is not ours to answer.
                    result.refusal = result.promptTaps == 0
                        ? "a system modal that is not the paste prompt came up; nothing was answered"
                        : "a system modal that is not the paste prompt is up after the prompt was answered"
                    result.available = buttons.compactMap(\.label)
                    return
                }
            } else if after.frontBundle == before.frontBundle {
                break
            } else if elapsed >= promptDeadline {
                result.refusal = "\(before.frontBundle ?? "the app") was not back in front \(Int(promptDeadline)) s in "
                    + "(\(after.frontBundle ?? "an unidentified app") is)"
                break
            }
            sleep(promptPoll)
            after = try read()
        }
        result.readback = HostAXTree.typed(text, before: before, after: after)
    }

    /// Hardware buttons `reticle-device button` presses, each measured on iOS
    /// 27.0.1: `lock` turns the display off (the tree reads the lock screen) and,
    /// pressed again, back on; the volume keys step the volume HUD's value
    /// (25% -> 31% -> 37% and back); `play-pause` handed the now-playing slot to
    /// Music on a device that was playing nothing. Siri is left out: it was off
    /// on the measuring device, so a press could not be told from a dropped one.
    public static let buttons = ["home", "lock", "volume-up", "volume-down", "play-pause"]

    /// Press a hardware button. `changed` is not checked: what a button does
    /// lands at its own pace (a HUD, a dimmed display), and the caller reads it.
    public func button(_ name: String) throws -> SystemActionResult {
        guard Self.buttons.contains(name) else {
            return SystemActionResult(dispatched: false, via: "button:\(name)", refusal: "no such button",
                                      available: Self.buttons)
        }
        _ = try call(["button", name])
        return SystemActionResult(dispatched: true, changed: nil, targetProcess: Self.springboard, via: "button:\(name)")
    }

    public func home() throws -> SystemActionResult {
        _ = try call(["home"])
        // The caller checks the side effect; claiming it here would be a verdict.
        return SystemActionResult(dispatched: true, changed: nil, targetProcess: Self.springboard, via: "home")
    }

    /// Bring an app forward WITHOUT restarting it (instruments launch with
    /// KillExisting=false), then report what is in front.
    public func activate(bundleId: String) throws -> SystemActionResult {
        _ = try call(["launch", bundleId])
        let after = try readTree()
        // With a system modal over it, the app can be in front and still not be
        // what the tree shows. Then nothing can be claimed either way.
        let changed: Bool? = after.overlayIsUp ? nil : after.frontBundle == bundleId
        return SystemActionResult(dispatched: true, changed: changed, targetProcess: bundleId, via: "activate")
    }

    public func screenshot() throws -> ScreenshotResult {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("reticle-device-\(UUID().uuidString).png").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try call(["screenshot", path])
        let png = try Data(contentsOf: URL(fileURLWithPath: path))
        return ScreenshotResult(pngBase64: png.base64EncodedString(), via: "system-host:display", degraded: [])
    }

    // MARK: - Transport

    func readTree() throws -> HostAXTree {
        try HostAXTree.decode(try call(["tree"]))
    }

    /// One `reticle-device` invocation; its single JSON line, or its error.
    func call(_ args: [String]) throws -> [String: Any] {
        // The tool bounds itself at 60 s; this only catches a tool that never exits.
        let r = Shell.runSync(tool, [udid] + args, timeout: .seconds(90))
        let line = r.out.split(separator: "\n").last.map(String.init) ?? ""
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            throw HelperError("reticle-device \(args.first ?? "") failed (exit \(r.code)): "
                + (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard obj["ok"] as? Bool == true else {
            throw HelperError("reticle-device \(args.first ?? ""): \(obj["error"] as? String ?? "failed")")
        }
        return obj
    }
}

/// Where `reticle-device` lives: `$RETICLE_DEVICE`, beside this host (a release),
/// or the cargo output of a source checkout.
func resolveDeviceTool() -> String? {
    let fm = FileManager.default
    if let env = ProcessInfo.processInfo.environment["RETICLE_DEVICE"] { return env }
    let selfDir = hostExecutableDirectory()
    let candidates = [
        selfDir.appendingPathComponent("reticle-device").path,
        // reticle-host/.build/<config>/ReticleHost -> repo root is three up.
        selfDir.appendingPathComponent("../../../reticle-device/target/release/reticle-device").standardized.path,
        fm.currentDirectoryPath + "/reticle-device/target/release/reticle-device",
    ]
    return candidates.first { fm.isExecutableFile(atPath: $0) }
}

/// One `reticle-device tree` answer, and the rules for reading it.
struct HostAXTree {
    struct App { let id: String; let pid: Int?; let bundleId: String? }
    struct Element {
        var children: [String] = []
        /// Set when the element belongs to another process than the application
        /// it was read under (a widget). Its frame is then that process's own,
        /// not the screen's (measured: a home-screen widget's elements at
        /// [0, 0, 174, 174]), so it is withheld rather than offered as a target.
        var pid: Int?
        var elementType: Int?
        var label: String?
        var value: String?
        var placeholder: String?
        var identifier: String?
        var frame: Rect?
        var enabled: Bool = true
    }

    var apps: [App]
    var nodes: [String: Element]
    /// `walk`, or `fresh (walk failed: …)`: how `reticle-device` read it.
    var via: String?

    static func decode(_ obj: [String: Any]) throws -> HostAXTree {
        let apps = (obj["apps"] as? [[String: Any]] ?? []).compactMap { a -> App? in
            guard let id = a["id"] as? String else { return nil }
            return App(id: id, pid: a["pid"] as? Int, bundleId: a["bundleId"] as? String)
        }
        var nodes: [String: Element] = [:]
        for (id, raw) in obj["nodes"] as? [String: [String: Any]] ?? [:] {
            var e = Element()
            e.children = raw["children"] as? [String] ?? []
            e.elementType = raw["elementType"] as? Int
            e.label = (raw["label"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            e.value = raw["value"] as? String
            e.placeholder = raw["placeholder"] as? String
            e.identifier = raw["identifier"] as? String
            if let f = raw["frame"] as? [Double], f.count == 4 {
                e.frame = Rect(x: f[0], y: f[1], width: f[2], height: f[3])
            }
            e.enabled = raw["enabled"] as? Bool ?? true
            e.pid = raw["pid"] as? Int
            if e.pid != nil { e.frame = nil }
            nodes[id] = e
        }
        guard apps.contains(where: { nodes[$0.id] != nil }) else {
            throw HelperError("the device's accessibility tree named no application")
        }
        var via = obj["via"] as? String
        if let why = obj["walkFailed"] as? String { via = "\(via ?? "fresh") (walk failed: \(why))" }
        return HostAXTree(apps: apps, nodes: nodes, via: via)
    }

    /// Why an element of another process has no frame (see `Element.pid`).
    static let foreignFrame = "frame-is-another-process-own-not-the-screen"

    /// XCUIElementType.icon: what a home screen is made of.
    static let iconType = 44
    static let buttonType = 9

    var front: App? { apps.first { nodes[$0.id] != nil } }
    var frontBundle: String? { front?.bundleId }
    var screenSize: (width: Double, height: Double)? {
        guard let f = front.flatMap({ nodes[$0.id]?.frame }), f.width > 0, f.height > 0 else { return nil }
        return (f.x + f.width, f.y + f.height)
    }

    /// Every element under the front application, depth first.
    func frontElements() -> [(id: String, element: Element)] {
        guard let root = front?.id else { return [] }
        var out: [(String, Element)] = []
        var seen = Set<String>()
        func walk(_ id: String) {
            guard seen.insert(id).inserted, let e = nodes[id] else { return }
            out.append((id, e))
            e.children.forEach(walk)
        }
        walk(root)
        return out
    }

    func frontButtons() -> [Element] {
        frontElements().map(\.element).filter { $0.elementType == Self.buttonType }
    }

    /// XCUIElementType.secureTextField: its value is bullets, not the text.
    static let secureFieldType = 50

    /// Which field took typing, by comparing two reads of the same app: the one
    /// element whose value changed. Matched by id, so a field that only moved
    /// still counts as the same field.
    static func typed(_ text: String, before: HostAXTree, after: HostAXTree) -> HostTypeResult.Readback {
        guard before.frontBundle == after.frontBundle else { return .init(landed: "unreadable:app-changed") }
        let old = Dictionary(before.frontElements().map { ($0.id, $0.element) }, uniquingKeysWith: { a, _ in a })
        let changed = after.frontElements().filter { old[$0.id] != nil && old[$0.id]?.value != $0.element.value }
        guard changed.count == 1, let field = changed.first?.element, let was = old[changed[0].id] else {
            return .init(landed: changed.isEmpty ? TypeReadback.Landed.none.rawValue : "unreadable:\(changed.count)-fields-changed")
        }
        let name = field.identifier ?? field.label ?? field.placeholder
        if field.elementType == secureFieldType {
            return .init(landed: "unreadable:secure-field", field: name)
        }
        let (b, a) = (was.value ?? "", field.value ?? "")
        return .init(landed: TypeReadback.classify(before: b, after: a, typed: text).landed.rawValue,
                     field: name, before: b, after: a)
    }

    /// SpringBoard in front and NOT showing the home screen: a system modal (or
    /// Control Center, or Notification Center) is covering whatever app ran.
    var overlayIsUp: Bool {
        frontBundle == IosHostSystemChannel.springboard
            && !frontElements().contains { $0.element.elementType == Self.iconType }
    }

    /// What changed between two reads, coarsely: who is in front, which labels it
    /// shows, and their values. Values matter: a switch flipped by a tap keeps its
    /// label and changes only its value (measured on a device: labels alone
    /// reported `changed=no` for a toggle that visibly flipped).
    var signature: String {
        (frontBundle ?? "?") + "|" + frontElements().map { "\($0.element.label ?? "")=\($0.element.value ?? "")" }
            .joined(separator: "\u{1f}")
    }

    func overlay() -> SystemObservation {
        guard overlayIsUp else {
            return SystemObservation(overlayPresent: false, sourceChannel: IosHostSystemChannel.channelName,
                                     targetProcess: IosHostSystemChannel.springboard, readVia: via)
        }
        return observation()
    }

    /// The front application's tree, when it is the one asked for. This channel
    /// reads only what is on screen, so a target that is not in front is refused
    /// with what IS there rather than answered with an empty tree.
    /// A system modal is reported as what it is: what is behind it is unreadable
    /// until it is answered, so naming SpringBoard as "in front" would mislead.
    func front(named bundle: String) throws -> SystemObservation {
        if overlayIsUp {
            let controls = frontButtons().compactMap(\.label).map { "\"\($0)\"" }.joined(separator: ", ")
            throw HelperError(
                "a system modal is covering the screen (controls: \(controls.isEmpty ? "none labelled" : controls)), "
                + "so \(bundle) cannot be read behind it. Read it with `system overlay` and answer it with "
                + "`system tap --label <control>` first"
            )
        }
        guard frontBundle == bundle else {
            throw HelperError(
                "\(bundle) is not in front (\(frontBundle ?? "an unidentified app") is). The host channel "
                + "reads only what is on screen — bring it forward first (`system home` / `system activate`)"
            )
        }
        return observation()
    }

    private func observation() -> SystemObservation {
        let elements = frontElements()
        var refs: [String: String] = [:]
        for (i, e) in elements.enumerated() { refs[e.id] = "s\(i + 1)" }
        var gaps = SystemNode.channelGaps
        gaps["isHittable"] = "system-host-has-no-hit-test"
        var nodes: [String: SystemNode] = [:]
        var parent: [String: String] = [:]
        for (id, e) in elements {
            for c in e.children { if let r = refs[c], parent[r] == nil { parent[r] = refs[id] } }
        }
        for (id, e) in elements {
            guard let ref = refs[id] else { continue }
            var unreadable = gaps
            if e.pid != nil { unreadable["frame"] = Self.foreignFrame }
            nodes[ref] = SystemNode(
                ref: ref,
                parentRef: parent[ref],
                children: e.children.compactMap { refs[$0] },
                role: SystemRole.fromElementType(e.elementType ?? 0),
                label: e.label,
                value: e.value,
                placeholder: e.placeholder,
                testId: e.identifier,
                frame: e.frame,
                isEnabled: e.enabled,
                isHittable: false,
                unreadable: unreadable
            )
        }
        return SystemObservation(
            rootRef: elements.first.flatMap { refs[$0.id] },
            nodes: nodes,
            overlayPresent: true,
            sourceChannel: IosHostSystemChannel.channelName,
            targetProcess: frontBundle,
            readVia: via
        )
    }

    /// A point on the screen in the HID digitizer's 0...65535 space, or nil when
    /// it is off screen.
    static func normalize(x: Double, y: Double, screen: (width: Double, height: Double)) -> (Int, Int)? {
        guard x >= 0, y >= 0, x <= screen.width, y <= screen.height else { return nil }
        return (Int((x / screen.width * 65535).rounded()), Int((y / screen.height * 65535).rounded()))
    }
}

/// What `system type` did. `readback.landed` uses `act type`'s vocabulary
/// (`exact`, `reformatted`, `partial`, `dropped`, `none`, `changed`), plus
/// `unreadable:<why>` when the tree cannot say.
public struct HostTypeResult: Sendable {
    public struct Readback: Sendable, Equatable {
        public var landed: String
        public var field: String?
        public var before: String?
        public var after: String?
    }

    public var dispatched: Bool
    public var app: String?
    public var refusal: String?
    public var available: [String] = []
    /// The paste prompt's button that was tapped, when one came up.
    public var prompt: String?
    /// How many times it was tapped: a first touch on it is sometimes not acted on.
    public var promptTaps = 0
    /// The prompt was still up when the bound ran out.
    public var promptStillUp = false
    /// `restored`, `cleared` (it held nothing that can be written back),
    /// or `restore-failed`.
    public var pasteboard: String?
    /// Types the pasteboard held that could not be put back.
    public var lost: [String] = []
    public var readback: Readback?

    public var describe: String {
        guard dispatched else {
            return "refused via=paste reason=\(refusal ?? "?")"
                + (available.isEmpty ? "" : " available=[\(available.joined(separator: ", "))]")
        }
        var line = "dispatched via=paste process=\(app ?? "?")"
        if let prompt {
            line += " prompt=\(promptStillUp ? "still-up" : "answered"):\(prompt)"
            if promptTaps > 1 { line += " promptTaps=\(promptTaps)" }
        }
        if let r = readback {
            line += " textLanded=\(r.landed)"
            if let f = r.field { line += " field=\(f)" }
            if let b = r.before, let a = r.after { line += " before=\"\(b)\" after=\"\(a)\"" }
        }
        if let refusal { line += " stopped=\"\(refusal)\" available=[\(available.joined(separator: ", "))]" }
        line += " pasteboard=\(pasteboard ?? "?")"
        if !lost.isEmpty { line += " pasteboardLost=[\(lost.joined(separator: ", "))]" }
        return line
    }
}
