import Foundation
import Testing
@testable import ReticleHostCore

/// `reticle trace log` — the read-back surface for recorded evidence.
///
/// What these pin is mostly about honesty under compression: the digest exists
/// to be short, and every shortening is a chance to imply something that was not
/// recorded. An action that changed nothing must not render the same as one
/// whose changes were merely cut for space, and a manifest that was already
/// capped at capture time must say so rather than pass its remainder off as the
/// whole picture.
@Suite("Trace digest")
struct TraceDigestTests {

    private func writeTrace(
        in root: URL,
        name: String,
        gesture: String = "tap",
        recordedAtMillis: Int64 = 1_782_875_008_204,
        selector: [String: Any]? = ["testId": "checkout.payButton"],
        params: [String: Any]? = nil,
        result: [String: Any]? = nil,
        diff: [[String: Any]] = [],
        artifacts: [String: Any] = [
            "beforeSnapshot": "before.snapshot.json", "afterSnapshot": "after.snapshot.json",
        ]
    ) throws {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var manifest: [String: Any] = [
            "traceVersion": 1,
            "platform": "android",
            "actionId": name,
            "packageName": "dev.reticle.sample",
            "recordedAtMillis": recordedAtMillis,
            "gesture": gesture,
            "result": result ?? ["gesture": gesture],
            "artifacts": artifacts,
            "diff": diff,
        ]
        if let selector { manifest["selector"] = selector }
        if let params { manifest["params"] = params }
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: dir.appendingPathComponent("trace.json"))
    }

    private func temporaryRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("reticle-trace-digest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func namesTheNodeThatAppearedInsteadOfABareRef() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(in: root, name: "1-tap", diff: [
            [
                "ref": "r102", "field": "present", "before": "false", "after": "true",
                "node": ["testId": "checkout.receipt", "role": "alert"],
            ],
        ])

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 6)

        #expect(text.contains("+ r102 [testId=checkout.receipt role=alert]"))
        // The mark carries "appeared"; repeating the field would be noise.
        #expect(!text.contains("present"))
    }

    @Test func distinguishesNothingHappenedFromNothingShown() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(in: root, name: "1-tap", recordedAtMillis: 1_782_875_000_000, diff: [])
        try writeTrace(
            in: root, name: "2-tap", recordedAtMillis: 1_782_875_001_000,
            diff: (0..<9).map { ["ref": "r\($0)", "field": "frame", "before": "0,0 1x1", "after": "0,\($0) 1x1"] }
        )

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 3)

        // An action that dispatched cleanly and moved nothing is a real finding,
        // and the single most likely thing a reader is looking for. It is also two
        // findings wearing one face — the gesture hit nothing, or it hit something
        // that answered where a snapshot cannot see — so the line names both.
        #expect(text.contains("(no observable change between before and after — usually the gesture hit nothing"))
        #expect(text.contains("answer out of tree or purely over the network)"))
        // The other action's hidden changes are counted by field, not vanished.
        #expect(text.contains("…6 more (frame 6)"))
    }

    @Test func aToastIsTheAnswerWhenTheDiffIsEmpty() async throws {
        // The measured blind spot: a submit answered by a Toast. On Android 11+
        // the toast is a SYSTEM window, so it is in neither snapshot and in
        // neither in-process screenshot — the pair is byte-identical and the step
        // used to read exactly like a tap that hit nothing.
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(
            in: root, name: "1-tap",
            result: ["gesture": "tap", "toast": "Amount exceeds your limit", "toastKind": "text"],
            diff: []
        )

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 6)

        #expect(text.contains("! transient message shown: \"Amount exceeds your limit\""))
        // And the empty diff stops implying the gesture missed, because here it
        // demonstrably did not.
        #expect(text.contains("(no other observable change between before and after)"))
        #expect(!text.contains("usually the gesture hit nothing"))
    }

    @Test func aCustomViewToastSaysWhereItsTextActuallyIs() async throws {
        // The complementary half: a `Toast.setView` toast is drawn by the APP, so
        // its text is a node in the tree and the queue record carries none. The
        // digest must not print an empty message as if the toast were silent.
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(
            in: root, name: "1-tap",
            result: [
                "gesture": "tap",
                "toast": "app-drawn custom view; its text is a node in the tree",
                "toastKind": "custom-view",
            ],
            diff: [["ref": "r59", "field": "present", "after": "true"]]
        )

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 6)

        #expect(text.contains("! transient toast raised [custom-view]"))
        #expect(text.contains("its text is a node in the tree"))
        // Not quoted as if the explanation were the message.
        #expect(!text.contains("transient message shown"))
    }

    @Test func surfacesThatTheManifestItselfWasAlreadyCapped() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(in: root, name: "1-tap", diff: [
            ["ref": "r1", "field": "text", "before": "one", "after": "two"],
            [
                "field": "truncated", "before": "242", "after": "100",
                "note": "dropped by field: frame 96, children 31",
            ],
        ])

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 6)

        // Two different losses — capture-time and render-time — and conflating
        // them would let a reader think they had seen everything recorded.
        #expect(text.contains("! manifest kept 100 of 242 changes"))
        #expect(text.contains("frame 96, children 31"))
        // The bookkeeping marker is not itself a change.
        #expect(!text.contains("~ truncated"))
    }

    @Test func recordsWhatWasTyped() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(
            in: root, name: "1-type", gesture: "type",
            selector: ["testId": "login.codeField"],
            params: ["text": "123456", "submit": "true"],
            diff: []
        )

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 6)

        #expect(text.contains("type  testId=login.codeField  text=\"123456\"  submit"))
    }

    @Test func aScreenLevelChangeRendersWithoutARefPlaceholder() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(in: root, name: "1-tap", diff: [
            ["field": "nodeCount", "before": "102", "after": "103"],
        ])

        let text = TraceDigest.render(try TraceDigest.entries(at: root), root: root, maxChanges: 6)

        // `-` is the disappeared mark; using it as a null-ref placeholder would
        // read as "a node called nodeCount went away".
        #expect(text.contains("~ nodeCount 102 → 103"))
        #expect(!text.contains("~ - nodeCount"))
    }

    @Test func readingAnEmptyDirectoryIsAnErrorThatSaysHowToRecord() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: (any Error).self) {
            _ = try TraceDigest.entries(at: root)
        }
    }

    // MARK: - the delta every `act` prints

    private func actTrace(_ root: URL, _ name: String, afterDelayMs: Int) -> [String: Any] {
        ["path": root.appendingPathComponent(name).path, "afterSnapshot": "after.snapshot.json",
         "afterDelayMs": afterDelayMs]
    }

    /// An empty diff printed by the acting command must keep the two-finding
    /// wording `trace log` uses — "no change" alone reads as a miss.
    @Test func actDeltaKeepsTheEmptyDiffAsTwoFindings() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeTrace(in: root, name: "1-tap")

        let lines = try #require(actDeltaLines(actTrace(root, "1-tap", afterDelayMs: 250)))

        #expect(lines[0] == "delta: 0 change(s), after-state read 250ms after the gesture"
            + " (a slower transition is not in it yet)")
        #expect(lines[1].contains("usually the gesture hit nothing, but an app can also answer out of tree"))
        #expect(!lines.contains { $0.contains("whole after-screen") })
    }

    /// A delta cut for space says what was cut AND where the whole after-screen is,
    /// so a large change is one command away instead of silently partial.
    @Test func actDeltaPointsAtTheWholeScreenWhenCut() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let diff: [[String: Any]] = (0..<10).map {
            ["ref": "r\($0)", "field": "present", "before": "false", "after": "true"]
        }
        try writeTrace(in: root, name: "1-tap", diff: diff)

        let lines = try #require(actDeltaLines(actTrace(root, "1-tap", afterDelayMs: 0), maxChanges: 3))

        #expect(lines[0] == "delta: 10 change(s), after-state read when --verify's poll returned")
        #expect(lines[1] == "  + r0")
        #expect(lines.contains("  …7 more (present 7)"))
        #expect(lines.last == "  whole after-screen: reticle ui compact "
            + root.appendingPathComponent("1-tap/after.snapshot.json").path)
    }

    @Test func actDeltaIsAbsentWithoutAReadableTrace() {
        #expect(actDeltaLines(["path": "/nonexistent/reticle-trace"]) == nil)
    }
}
