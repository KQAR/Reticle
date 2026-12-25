import Foundation
import ReticleHostIos
import ReticleHostShared
import ReticleProtocol

/// The `system` command family: the out-of-process channel, kept in its own
/// namespace so its results can never be mistaken for the app's own.
///
/// `ui` and `act` read and drive the app FROM INSIDE it. `system` reads and drives
/// what is OUTSIDE it — a permission alert, SpringBoard — and sees far less of
/// whatever it touches. Separate commands mean a caller always knows which of the
/// two answered, without having to inspect a source field.
enum ReticleSystemCommands {

    static let usage = """
    usage: reticle system <prepare|status|stop|overlay|tree|tap|swipe|drag|type|home|button|activate|screenshot> [options]

      prepare --team <id>   (runner) build, sign and install the runner on the device (once)
      status                whether the channel can reach the device
      stop                  end the device's resident session (host) / shut the runner down
      overlay               read what is covering the app right now
      tree [what]           read a named target: home | <bundle-id> (default: topmost)
      tap --label <text>    tap a labelled control on the system layer
      tap --point <x,y>     tap an absolute screen coordinate
      swipe --from <x,y> --to <x,y> [--duration <ms>]
                            (host) one finger across the screen, any process: page the home
                            screen, scroll a list; from the top edge, left of the notch it
                            pulls down Notification Center, right of it Control Center
                            (default --duration 300)
      drag --from <x,y> --to <x,y> [--hold <ms>] [--duration <ms>]
                            (host) press and HOLD first, then move: picks an item up (a
                            home-screen icon) where a swipe would scroll or tap
                            (default --hold 500, --duration 1000)
      type --text <text>    (host) paste into the focused field of the app in front, for an
                            app without the agent; answers the paste prompt, reads back what
                            landed, and puts the user's pasteboard back
      screenshot [--out f]  display-level PNG, including whatever covers the app
      home                  press Home (sends the app under test to the background)
      button <name>         (host) press a hardware button: home, lock, volume-up,
                            volume-down, play-pause. `lock` turns the display off; press it
                            again to wake, then `swipe` up from the bottom edge to unlock
                            (a device with a passcode stays locked)
      activate --package <bundle>
                            bring an app back to the front WITHOUT restarting it

    options:
      --via host|runner     host (default): driven from this Mac over a CoreDevice tunnel,
                            nothing installed on the device. runner: the XCUITest runner
      --serial <udid>       target device (defaults to the only attached one)
      --package <bundle>    the app under test, used for port-collision checks
    """

    static func dispatch(_ args: Args) async throws {
        guard (args.option("target") ?? "android") == "ios" else {
            throw HelperError(
                "the system channel is iOS-only; pass --target ios"
            )
        }

        let sub = args.positional(1)
        switch sub {
        case "prepare": try await prepare(args)
        case "status": try await status(args)
        case "stop": try await stop(args)
        case "overlay": try await overlay(args)
        case "tree": try await tree(args)
        case "tap": try await tap(args)
        case "swipe", "drag": try await swipe(args, gesture: sub!)
        case "button": try await button(args)
        case "type": try await type(args)
        case "screenshot": try await screenshot(args)
        case "home": try await home(args)
        case "activate": try await activate(args)
        default:
            // Name what IS available rather than only what the caller typed.
            throw HelperError(usage + (sub.map { "\n  (got '\($0)')" } ?? ""))
        }
    }

    // MARK: - Commands

    static func prepare(_ args: Args) async throws {
        guard let team = args.option("team") else {
            let teams = await describeTeams()
            throw HelperError(
                "system prepare needs a signing team: --team <id>. A device build must be "
                + "signed with YOUR team; usable teams on this machine: "
                + teams
            )
        }
        let backend = try await makeBackend(args)
        let outcome = try await backend.prepare(team: team, runnerProjectPath: runnerProjectPath())

        var line = "system prepared: state=\(outcome.state.rawValue) device=\(outcome.deviceId)"
        if outcome.replacedExisting {
            // Never swap something out from under the caller silently.
            line += " replaced=previous-install"
        }
        print(line)
        print("  next: any `system` command starts it; no rebuild happens per session")
    }

    static func status(_ args: Args) async throws {
        if let host = try await hostChannel(args) {
            print(host.status())
            return
        }
        let backend = try await makeBackend(args)
        let s = await backend.status()
        print(s.describe)
        if let advice = s.advice { print("  \(advice)") }
    }

    static func stop(_ args: Args) async throws {
        if let host = try await hostChannel(args) {
            print(try host.stop())
            return
        }
        let backend = try await makeBackend(args)
        let outcome = await backend.stop()
        // Stopping something that was already stopped is success: it is the state
        // the caller asked for.
        print(outcome.hadLiveInstance
              ? "system stopped: state=\(outcome.state.rawValue)"
              : "system stopped: nothing was running (state=\(outcome.state.rawValue))")
    }

    // MARK: - Reading

    static func overlay(_ args: Args) async throws {
        if let host = try await hostChannel(args) {
            render(try host.overlay(), args: args)
            return
        }
        let backend = try await makeBackend(args)
        render(try await backend.overlay(), args: args)
    }

    static func tree(_ args: Args) async throws {
        // Positional, NOT `--target`: that flag already means the platform
        // (ios/android) everywhere else in this CLI, and reusing it here made
        // `system tree --target home` parse as "platform=home" and get refused as
        // non-iOS. One flag, one meaning.
        let raw = args.positional(2) ?? "topmost"
        let target: SystemReadTarget
        switch raw {
        case "topmost": target = .topmostOverlay
        case "home": target = .home
        default: target = .app(bundleId: raw)
        }
        if let host = try await hostChannel(args) {
            render(try host.tree(target: target), args: args)
            return
        }
        let backend = try await makeBackend(args)
        render(try await backend.tree(target: target), args: args)
    }

    /// Print an observation.
    ///
    /// The first line always states the CHANNEL and the process, because these
    /// nodes are not the app's own tree and must never be read as if they were.
    static func render(_ obs: SystemObservation, args: Args) {
        var head = "channel=\(obs.sourceChannel)"
        if let p = obs.targetProcess { head += " process=\(p)" }
        if let via = obs.readVia { head += " read=\(via)" }
        if obs.runnerRestarted {
            // Starting or restarting the runner took the foreground from whatever
            // was there — observable interference the caller would otherwise
            // attribute to the app under test.
            head += " warning:runner-started-mid-command"
        }
        print(head)

        guard obs.overlayPresent else {
            // The positive answer, spelled out. An empty tree here would make the
            // caller guess between "nothing is covering it" and "the read failed".
            print("overlay: none — nothing is covering the app right now")
            return
        }

        if let t = obs.truncation {
            print("truncated: returned=\(t.returned) limit=\(t.limit) reason=\(t.reason)")
        }

        guard let rootRef = obs.rootRef else { return }
        printNode(rootRef, in: obs, depth: 0)

        // State the channel's blind spots once per read, rather than repeating a
        // dozen `unreadable` keys on every node.
        let gaps = obs.nodes[rootRef]?.unreadable.keys.sorted() ?? []
        if !gaps.isEmpty {
            print("unreadable by this channel: \(gaps.joined(separator: ", "))")
            print("  (read those through `ui`/`act` on the app's own tree instead)")
        }
    }

    private static func printNode(_ ref: String, in obs: SystemObservation, depth: Int) {
        guard let node = obs.nodes[ref] else { return }
        let pad = String(repeating: "  ", count: depth)
        var line = "\(pad)#\(node.ref) \(node.role.wireName)"
        if let id = node.testId { line += " id=\(id)" }
        if let label = node.label { line += " \"\(label)\"" }
        if let value = node.value, value != node.label { line += " value=\(value)" }
        if let f = node.frame {
            line += " @[\(Int(f.x)),\(Int(f.y)) \(Int(f.width))x\(Int(f.height))]"
        }
        if !node.isEnabled { line += " disabled" }
        if node.isHittable { line += " hittable" }
        print(line)
        for child in node.children { printNode(child, in: obs, depth: depth + 1) }
    }

    static func screenshot(_ args: Args) async throws {
        let shot: ScreenshotResult
        if let host = try await hostChannel(args) {
            shot = try host.screenshot()
        } else {
            shot = try await makeBackend(args).screenshot()
        }
        let path = args.option("out") ?? "system-screenshot.png"
        guard let data = Data(base64Encoded: shot.pngBase64) else {
            throw HelperError("the runner returned an unreadable image")
        }
        try data.write(to: URL(fileURLWithPath: path))

        // Always state the framing. An in-process screenshot on a device renders
        // only this app's own layers, so the two pictures answer different
        // questions and a caller must be able to tell which one they are holding.
        var line = "wrote \(path) (\(data.count) bytes) via=\(shot.via ?? "unknown")"
        line += " framing=display-level (includes other processes)"
        if !shot.degraded.isEmpty { line += " degraded=[\(shot.degraded.joined(separator: ", "))]" }
        print(line)
    }

    // MARK: - Driving

    static func tap(_ args: Args) async throws {
        let host = try await hostChannel(args)
        if let label = args.option("label") {
            if let host {
                print(try host.tap(label: label).describe)
            } else {
                print(try await makeBackend(args).act { try $0.tap(label: label) }.describe)
            }
            return
        }
        guard args.option("point") != nil else {
            throw HelperError("system tap needs --label <text> or --point <x,y>")
        }
        let (x, y) = try point(args, "point")
        if let host {
            print(try host.tap(x: x, y: y).describe)
        } else {
            print(try await makeBackend(args).act { try $0.tap(x: x, y: y) }.describe)
        }
    }

    static func swipe(_ args: Args, gesture: String) async throws {
        guard args.option("from") != nil, args.option("to") != nil else {
            throw HelperError("system \(gesture) needs --from <x,y> and --to <x,y>")
        }
        let (from, to) = (try point(args, "from"), try point(args, "to"))
        let drag = gesture == "drag"
        let duration = try milliseconds(args, "duration", default: drag ? 1000 : 300, min: 1)
        let hold = drag ? try milliseconds(args, "hold", default: 500, min: 1) : 0
        if !drag, args.option("hold") != nil {
            throw HelperError("--hold is `system drag`'s: a swipe that holds first is a drag")
        }
        guard let host = try await hostChannel(args) else {
            throw HelperError("system \(gesture) is host-only: the runner channel has no gesture path (drop --via runner)")
        }
        print(try host.swipe(from: from, to: to, durationMs: duration, holdMs: hold, gesture: gesture).describe)
    }

    static func button(_ args: Args) async throws {
        guard let name = args.positional(2) else {
            throw HelperError("system button needs a name: \(IosHostSystemChannel.buttons.joined(separator: ", "))")
        }
        guard let host = try await hostChannel(args) else {
            throw HelperError("system button is host-only: the runner channel presses only Home (`system home`)")
        }
        print(try host.button(name).describe)
    }

    /// `--<flag> x,y` as two numbers.
    static func point(_ args: Args, _ flag: String) throws -> (x: Double, y: Double) {
        let parts = (args.option(flag) ?? "").split(separator: ",")
        guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) else {
            throw HelperError("--\(flag) wants two numbers: --\(flag) 120,480")
        }
        return (x, y)
    }

    /// `--<flag> <ms>`, bounded so one gesture stays well inside a device call.
    static func milliseconds(_ args: Args, _ flag: String, default value: Int, min: Int) throws -> Int {
        guard let raw = args.option(flag) else { return value }
        guard let ms = Int(raw), (min...10_000).contains(ms) else {
            throw HelperError("--\(flag) wants milliseconds from \(min) to 10000 (got '\(raw)')")
        }
        return ms
    }

    static func type(_ args: Args) async throws {
        guard let text = args.option("text") else {
            throw HelperError("system type needs --text <text>")
        }
        guard let host = try await hostChannel(args) else {
            throw HelperError("system type is host-only: the runner channel has no paste path (drop --via runner)")
        }
        print(try host.type(text: text).describe)
    }

    static func home(_ args: Args) async throws {
        if let host = try await hostChannel(args) {
            print(try host.home().describe)
            return
        }
        let backend = try await makeBackend(args)
        print(try await backend.act { try $0.home() }.describe)
    }

    static func activate(_ args: Args) async throws {
        guard let bundleId = args.option("package") ?? args.option("bundle-id") else {
            throw HelperError("system activate needs --package <bundle-id>")
        }
        if let host = try await hostChannel(args) {
            print(try host.activate(bundleId: bundleId).describe)
            return
        }
        let backend = try await makeBackend(args)
        print(try await backend.act { try $0.activate(bundleId: bundleId) }.describe)
    }

    // MARK: - Wiring

    /// The host channel, unless `--via runner` asked for the XCUITest one (nil).
    static func hostChannel(_ args: Args) async throws -> IosHostSystemChannel? {
        switch args.option("via") ?? "host" {
        case "host": return try await IosHostSystemChannel.make(udid: try deviceId(args))
        case "runner": return nil
        case let other: throw HelperError("--via is host or runner (got '\(other)')")
        }
    }

    static func deviceId(_ args: Args) throws -> String {
        guard let udid = args.option("serial") ?? soleAttachedDevice() else {
            throw HelperError(
                "could not tell which device to use: pass --serial <udid> "
                + "(`idevice_id -l` lists attached devices)"
            )
        }
        return udid
    }

    static func makeBackend(_ args: Args) async throws -> IosSystemBackend {
        let udid = try deviceId(args)
        let appBundleId = args.option("package") ?? args.option("bundle-id") ?? ""
        return try await IosSystemBackend.make(udid: udid, appBundleId: appBundleId)
    }

    /// The single attached device, when there is exactly one. Ambiguity is refused
    /// rather than guessed: driving the wrong phone is worse than being asked.
    static func soleAttachedDevice() -> String? {
        // `idevice_id` is not always installed; a missing binary comes back as a
        // launch failure (code -1), which falls out of the count check below as
        // "not exactly one device" — the same answer it always gave.
        let result = Shell.runSync("/usr/bin/env", ["idevice_id", "-l"], timeout: .seconds(10))
        let ids = result.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return ids.count == 1 ? ids[0] : nil
    }

    static func describeTeams() async -> String {
        let teams = await IosRunnerLifecycle.usableTeams().sorted()
        return teams.isEmpty ? "(none found on this machine)" : teams.joined(separator: ", ")
    }

    /// Where the runner project lives, relative to the installed CLI or the repo.
    static func runnerProjectPath() -> String {
        if let override = ProcessInfo.processInfo.environment["RETICLE_RUNNER_PROJECT"] {
            return override
        }
        return "reticle-runner-ios/ReticleRunner.xcodeproj"
    }
}
