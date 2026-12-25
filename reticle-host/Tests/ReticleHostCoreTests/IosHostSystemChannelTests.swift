import Foundation
import Testing
@testable import ReticleHostIos
import ReticleHostShared
import ReticleProtocol

/// The rules for reading `reticle-device tree`, pinned against the three shapes a
/// real device (iOS 27.0.1) was measured to report.
@Suite("host system channel tree")
struct IosHostSystemChannelTests {

    private func node(_ type: Int, _ label: String? = nil, children: [String] = [],
                      frame: [Double] = [0, 0, 10, 10], id: String? = nil, value: String? = nil) -> [String: Any] {
        var n: [String: Any] = ["elementType": type, "children": children, "frame": frame, "enabled": true]
        if let label { n["label"] = label }
        if let id { n["identifier"] = id }
        if let value { n["value"] = value }
        return n
    }

    private func tree(bundle: String?, root: [String: Any], _ rest: [String: [String: Any]]) throws -> HostAXTree {
        var app: [String: Any] = ["id": "1", "pid": 42]
        if let bundle { app["bundleId"] = bundle }
        var nodes = rest
        nodes["1"] = root
        return try HostAXTree.decode(["apps": [app], "nodes": nodes])
    }

    /// A system modal: SpringBoard in front holding only the modal's texts and
    /// buttons. The device reports no alert element at all.
    private func alertUp() throws -> HostAXTree {
        try tree(bundle: "com.apple.springboard",
                 root: node(1, " ", children: ["2", "3", "4"], frame: [0, 0, 428, 926]),
                 ["2": node(48, "Title"),
                  "3": node(9, "Later", frame: [70, 491, 140, 48]),
                  "4": node(9, "Allow", frame: [218, 491, 140, 48])])
    }

    @Test func springBoardWithoutIconsIsAnOverlay() throws {
        let t = try alertUp()
        #expect(t.overlayIsUp)
        let obs = t.overlay()
        #expect(obs.overlayPresent)
        #expect(obs.sourceChannel == "system-host")
        #expect(obs.targetProcess == "com.apple.springboard")
        // A blank root label is no label, not a " " label.
        #expect(obs.nodes["s1"]?.label == nil)
        #expect(obs.nodes["s3"]?.parentRef == "s1")
        #expect(obs.nodes["s1"]?.children == ["s2", "s3", "s4"])
        #expect(t.frontButtons().compactMap(\.label) == ["Later", "Allow"])
    }

    @Test func theHomeScreenIsNotAnOverlay() throws {
        let t = try tree(bundle: "com.apple.springboard",
                         root: node(1, children: ["2"], frame: [0, 0, 428, 926]),
                         ["2": node(HostAXTree.iconType, "Settings")])
        #expect(!t.overlayIsUp)
        #expect(t.overlay().overlayPresent == false)
        #expect(try t.front(named: "com.apple.springboard").nodes.count == 2)
    }

    @Test func anAppInFrontIsReadByNameAndRefusedUnderAnyOther() throws {
        let t = try tree(bundle: "dev.reticle.sampleios",
                         root: node(1, "SampleApp", children: ["2"], frame: [0, 0, 428, 926]),
                         ["2": node(49, children: [], id: "swiftui.nickname", value: "abc")])
        #expect(!t.overlayIsUp)
        let obs = try t.front(named: "dev.reticle.sampleios")
        #expect(obs.nodes["s2"]?.testId == "swiftui.nickname")
        #expect(obs.nodes["s2"]?.value == "abc")
        #expect(obs.nodes["s2"]?.role == .textField)
        do {
            _ = try t.front(named: "com.apple.springboard")
            Issue.record("a target that is not in front must be refused, not answered empty")
        } catch let e as HelperError {
            #expect(e.message.contains("dev.reticle.sampleios is"))
        }
    }

    /// Under a modal the tree is SpringBoard's, but "SpringBoard is in front" is
    /// the wrong answer: the refusal names the modal and its controls.
    @Test func aReadUnderASystemModalNamesTheModal() throws {
        for target in ["dev.reticle.sampleios", "com.apple.springboard"] {
            do {
                _ = try alertUp().front(named: target)
                Issue.record("a read under a modal must be refused")
            } catch let e as HelperError {
                #expect(e.message.contains("system modal"))
                #expect(e.message.contains("\"Later\", \"Allow\""))
            }
        }
    }

    // This channel has no hit test; a constant `false` must say so.
    @Test func hittabilityIsDeclaredUnreadable() throws {
        let n = try alertUp().overlay().nodes["s3"]
        #expect(n?.isHittable == false)
        #expect(n?.unreadable["isHittable"] != nil)
        #expect(n?.unreadable["isVisible"] != nil)
    }

    @Test func aTapChangesTheSignatureOnlyWhenTheScreenChanged() throws {
        let a = try alertUp(), b = try alertUp()
        #expect(a.signature == b.signature)
        let home = try tree(bundle: "com.apple.springboard",
                            root: node(1, children: ["2"]), ["2": node(HostAXTree.iconType, "Settings")])
        #expect(a.signature != home.signature)
    }

    // A flipped switch keeps its label; only its value moves.
    @Test func aValueOnlyChangeChangesTheSignature() throws {
        func toggle(_ v: String) throws -> HostAXTree {
            try tree(bundle: "com.example.app", root: node(1, children: ["2"]), ["2": node(40, "Switch", value: v)])
        }
        #expect(try toggle("1").signature != toggle("0").signature)
    }

    @Test func pointsNormalizeToTheDigitizerRangeAndOffScreenIsRefused() throws {
        let screen = try alertUp().screenSize!
        #expect(screen.width == 428 && screen.height == 926)
        #expect(HostAXTree.normalize(x: 0, y: 0, screen: screen)! == (0, 0))
        #expect(HostAXTree.normalize(x: 428, y: 926, screen: screen)! == (65535, 65535))
        #expect(HostAXTree.normalize(x: 214, y: 463, screen: screen)! == (32768, 32768))
        #expect(HostAXTree.normalize(x: 429, y: 10, screen: screen) == nil)
        #expect(HostAXTree.normalize(x: -1, y: 10, screen: screen) == nil)
    }

    private func app(field: String?, type: Int = 49, other: String = "Taps: 0") throws -> HostAXTree {
        try tree(bundle: "dev.reticle.sampleios",
                 root: node(1, "SampleApp", children: ["2", "3"], frame: [0, 0, 428, 926]),
                 ["2": node(type, children: [], id: "swiftui.nickname", value: field),
                  "3": node(48, other)])
    }

    /// `system type` reads back the one field whose value changed, in `act
    /// type`'s vocabulary.
    @Test func pastedTextIsReadBackFromTheFieldThatChanged() throws {
        let r = HostAXTree.typed("abc", before: try app(field: "x"), after: try app(field: "xabc"))
        #expect(r == .init(landed: "exact", field: "swiftui.nickname", before: "x", after: "xabc"))
        #expect(HostAXTree.typed("abc", before: try app(field: nil), after: try app(field: nil)).landed == "none")
        #expect(HostAXTree.typed("abc", before: try app(field: nil), after: try app(field: "ABC")).landed == "changed")
    }

    @Test func aSecureFieldOrAnAmbiguousChangeIsUnreadableNotGuessed() throws {
        let secure = HostAXTree.typed("pw", before: try app(field: nil, type: 50), after: try app(field: "••", type: 50))
        #expect(secure.landed == "unreadable:secure-field")
        // Only labels changed: no value moved, so nothing claims the text landed.
        let r = HostAXTree.typed("a", before: try app(field: "", other: "Taps: 0"), after: try app(field: "", other: "Taps: 1"))
        #expect(r.landed == "none")
    }

    private func pastePrompt(buttons: [String] = ["Don't Allow Paste", "Allow Paste"]) throws -> HostAXTree {
        var rest: [String: [String: Any]] = ["2": node(48, "Title")]
        for (i, label) in buttons.enumerated() {
            rest["\(i + 3)"] = node(9, label, frame: [70 + Double(i) * 148, 491, 140, 48])
        }
        return try tree(bundle: "com.apple.springboard",
                        root: node(1, " ", children: ["2"] + buttons.indices.map { "\($0 + 3)" }, frame: [0, 0, 428, 926]),
                        rest)
    }

    private func homeScreen() throws -> HostAXTree {
        try tree(bundle: "com.apple.springboard", root: node(1, children: ["2"], frame: [0, 0, 428, 926]),
                 ["2": node(HostAXTree.iconType, "Settings")])
    }

    /// Runs the paste-prompt loop against scripted reads on a fake clock: each
    /// poll advances it, and the last read repeats once the script runs out.
    private func answer(_ reads: [HostAXTree]) throws -> (HostTypeResult, taps: [Double]) {
        var clock = Date(timeIntervalSince1970: 0)
        var queue = reads[...]
        var taps: [Double] = []
        var result = HostTypeResult(dispatched: true)
        try IosHostSystemChannel.answerPastePrompt(
            "abc", before: try app(field: "x"), into: &result,
            read: { queue.count > 1 ? queue.removeFirst() : queue.first! },
            tap: { _, _ in taps.append(clock.timeIntervalSince1970) },
            now: { clock }, sleep: { clock += $0 })
        return (result, taps)
    }

    /// Measured: the first touch on a fresh paste prompt was not acted on and the
    /// prompt stayed up; a second one took it down. The text is read back only
    /// once the app is in front again, never against SpringBoard.
    @Test func aPromptThatIgnoresTheFirstTapIsTappedAgainAndTheAppAwaited() throws {
        let up = try pastePrompt()
        let going = try pastePrompt(buttons: [])
        let (r, taps) = try answer(Array(repeating: up, count: 8) + [going, try app(field: "xabc")])
        #expect(taps.count == 2)
        #expect(taps[1] - taps[0] >= IosHostSystemChannel.promptRetapAfter)
        #expect(r.readback == .init(landed: "exact", field: "swiftui.nickname", before: "x", after: "xabc"))
        #expect(r.refusal == nil)
        #expect(r.describe.contains("prompt=answered:Allow Paste promptTaps=2 textLanded=exact"))
    }

    @Test func aPromptThatNeverGoesIsReportedStillUpAfterBoundedTaps() throws {
        let (r, taps) = try answer([try pastePrompt()])
        #expect(taps.count == IosHostSystemChannel.promptMaxTaps)
        #expect(r.readback == nil)
        #expect(r.describe.contains("prompt=still-up:Allow Paste"))
        #expect(r.refusal?.contains("still up") == true)
    }

    @Test func noPromptIsReadBackAtOnceAndAnotherModalIsNotAnswered() throws {
        let (plain, none) = try answer([try app(field: "xabc")])
        #expect(none.isEmpty && plain.prompt == nil && plain.readback?.landed == "exact")
        let (other, untapped) = try answer([try pastePrompt(buttons: ["Later", "Settings"])])
        #expect(untapped.isEmpty)
        #expect(other.refusal?.contains("not the paste prompt") == true)
        #expect(other.available == ["Later", "Settings"])
    }

    @Test func anAppThatDoesNotComeBackIsReportedNotReadAgainstSpringBoard() throws {
        let (r, _) = try answer([try pastePrompt(), try pastePrompt(buttons: []), try homeScreen()])
        #expect(r.readback?.landed == "unreadable:app-changed")
        #expect(r.refusal?.contains("was not back in front") == true)
    }

    /// Which read answered is carried through to the observation, with why the
    /// walk did not when the slower path did.
    @Test func theReadPathIsReported() throws {
        let app: [String: Any] = ["id": "1", "pid": 42, "bundleId": "com.apple.springboard"]
        let nodes: [String: Any] = ["1": node(1, children: ["2"], frame: [0, 0, 428, 926]), "2": node(9, "OK")]
        let walked = try HostAXTree.decode(["apps": [app], "nodes": nodes, "via": "walk"])
        #expect(walked.overlay().readVia == "walk")
        let fresh = try HostAXTree.decode(["apps": [app], "nodes": nodes, "via": "fresh",
                                           "walkFailed": "no answer to request type 4 within 2000 ms"])
        #expect(fresh.overlay().readVia == "fresh (walk failed: no answer to request type 4 within 2000 ms)")
        // The runner channel has no such distinction; the field stays empty.
        #expect(SystemObservation(overlayPresent: false).readVia == nil)
    }

    /// A home-screen widget's elements belong to the widget's process and come
    /// with frames in that process's own space (measured: [0, 0, 174, 174] for a
    /// widget at the top of the Today view). They are kept, named as foreign,
    /// and their frame is declared unreadable instead of offered as a target.
    @Test func anElementOfAnotherProcessHasNoScreenFrame() throws {
        var widget = node(9, "Photos", frame: [0, 0, 174, 174])
        widget["pid"] = 77
        let t = try tree(bundle: "com.apple.springboard",
                         root: node(1, children: ["2"], frame: [0, 0, 428, 926]),
                         ["2": widget])
        #expect(t.nodes["2"]?.frame == nil)
        let obs = t.overlay()
        #expect(obs.nodes["s2"]?.label == "Photos")
        #expect(obs.nodes["s2"]?.frame == nil)
        #expect(obs.nodes["s2"]?.unreadable["frame"] == HostAXTree.foreignFrame)
        #expect(obs.nodes["s1"]?.unreadable["frame"] == nil)
    }

    @Test func aTreeThatNamesNoApplicationIsAnError() {
        #expect(throws: HelperError.self) {
            try HostAXTree.decode(["apps": [], "nodes": [:] as [String: Any]])
        }
    }

    // MARK: - Gestures and buttons, against a stand-in `reticle-device`

    /// A `reticle-device` that answers `tree` with a 428x926 home screen whose
    /// one icon is labelled by the file `label` (so a test can change the screen
    /// between reads), answers everything else with ok, and logs each call's
    /// arguments, one line per call.
    private func fakeDevice() throws -> (IosHostSystemChannel, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-fake-device-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "Settings".write(to: dir.appendingPathComponent("label"), atomically: true, encoding: .utf8)
        let script = dir.appendingPathComponent("reticle-device")
        try """
        #!/bin/sh
        cd "$(dirname "$0")"
        shift; echo "$*" >> calls
        if [ "$1" = tree ]; then
          echo '{"ok":true,"apps":[{"id":"1","pid":1,"bundleId":"com.apple.springboard"}],"nodes":{"1":{"elementType":1,"children":["2"],"frame":[0,0,428,926]},"2":{"elementType":44,"label":"'"$(cat label)"'"}}}'
        else
          [ "$1" = swipe ] && echo Photos > label
          echo '{"ok":true}'
        fi
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (IosHostSystemChannel(udid: "fake", tool: script.path), dir)
    }

    /// `call` goes through `Shell.runSync`, which blocks its thread until a task on
    /// the cooperative pool finishes. A synchronous `@Test` runs ON that pool, so a
    /// few of these in parallel on a small CI runner left no thread for the task and
    /// hung the whole run. Run the channel on a GCD thread instead.
    private func offPool<T: Sendable>(_ body: @escaping () throws -> T) async throws -> T {
        nonisolated(unsafe) let body = body
        return try await withCheckedThrowingContinuation { c in
            DispatchQueue.global().async { c.resume(with: Result { try body() }) }
        }
    }

    private func calls(_ dir: URL) throws -> [String] {
        try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// A swipe goes out as digitizer units, the hold beside the duration, and is
    /// bracketed by two reads so `changed` is compared rather than assumed.
    @Test func aDragGoesOutInDigitizerUnitsWithItsHoldAndIsCompared() async throws {
        let (channel, dir) = try fakeDevice()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try await offPool { try channel.swipe(from: (214, 0), to: (214, 463), durationMs: 1000, holdMs: 500, gesture: "drag") }
        #expect(try calls(dir) == ["tree", "swipe 32768 0 32768 32768 1000 500", "tree"])
        #expect(r.dispatched && r.changed == true)
        #expect(r.via == "drag:214,0->214,463")
    }

    @Test func aSwipeWithAnEndOffScreenIsRefusedBeforeAnythingMoves() async throws {
        let (channel, dir) = try fakeDevice()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try await offPool { try channel.swipe(from: (214, 463), to: (500, 463), durationMs: 300, holdMs: 0, gesture: "swipe") }
        #expect(!r.dispatched)
        #expect(r.refusal?.contains("500,463 is outside the 428x926 screen") == true)
        #expect(try calls(dir) == ["tree"])
    }

    /// An unknown button is refused with the ones that exist, and never sent;
    /// a known one is sent by name and claims no change it did not check.
    @Test func buttonsAreSentByNameAndAnUnknownOneIsRefusedWithTheList() async throws {
        let (channel, dir) = try fakeDevice()
        defer { try? FileManager.default.removeItem(at: dir) }
        let siri = try channel.button("siri")
        #expect(!siri.dispatched && siri.available == IosHostSystemChannel.buttons)
        let lock = try await offPool { try channel.button("lock") }
        #expect(lock.dispatched && lock.changed == nil)
        #expect(try calls(dir) == ["button lock"])
    }
}
