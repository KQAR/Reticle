import Foundation
import ReticleHostAct
import ReticleHostShared
import ReticleProtocol

/// Android `act type`: focus the named field and check that it took focus, type, then
/// read the field back and say what is in it — `chars=N` only ever counted what was
/// SENT. The helper supplies the device I/O: `input`, `setClipboard`, `editorAction`.
struct AndroidTypeText {
    let fetch: SnapshotFetch
    /// One `input` RPC. Returns nil on success, else why it failed.
    let input: ([String: Any]) throws -> String?
    let setClipboard: (String) throws -> Void
    let editorAction: () throws -> [String: Any]
    var focusSettleMs = 200
    var readbackSettleMs = 250

    /// Reads before a field that did not change is taken as final. One is enough for a
    /// View; a DOM input's value arrives through the page's own handlers (measured: a
    /// field that ended up holding `00-001` read back empty on the first attempt).
    private static let readbackAttempts = 3
    /// More for `--clear`: a masked input passes through several intermediate values.
    private static let clearAttempts = 6
    /// A longer field is not cleared: one DEL per character is a burst of real input,
    /// the shape of dispatch this whole check distrusts.
    private static let maxDeletes = 64

    /// `resolve` is nil when the caller named no target: type into the current focus.
    /// `reref` names the same target in a LATER capture, where every ref may differ.
    func run(
        _ params: [String: Any], first: Snapshot?,
        resolve: ((Snapshot?) async throws -> SelectorResolution.Resolved)?, reref: (Snapshot) -> String?
    ) async throws -> ([String: Any], SelectorResolution.Resolved?) {
        guard let text = params["text"] as? String else { throw HelperError("type needs 'text'") }
        // The tree just before the characters go out, read once for both checks: where
        // focus went, and what the field held (the read-back's baseline).
        var before: Snapshot?
        var focus: SelectorResolution.Resolved?
        var targetRef: String?
        var landing = TypeFocus.Landing.unknown
        var retargeted: String?
        if let resolve {
            let target = try await resolve(first)
            focus = target
            func tap(_ point: Point) async throws {
                _ = try input(["kind": "tap", "x": Int(point.x), "y": Int(point.y)])
                try await Task.sleep(for: .milliseconds(focusSettleMs))
                before = try? await fetch()
                // The resolved ref belongs to the capture it came from, and the tap is
                // what invalidates it: scrolling the field into view or a DOM re-render
                // renumbers the tree. Measured on a real form: three refusals in a row
                // for a field that did hold focus.
                targetRef = before.flatMap(reref) ?? target.ref
                landing = before.map { TypeFocus.classify($0, targetRef: targetRef) } ?? .unknown
            }
            try await tap(target.point)
            if !landing.isLanded {
                // One retarget, and only when it is not a guess.
                let candidate = before.flatMap { snapshot in
                    targetRef.flatMap { TypeFocus.soleFocusableInput(snapshot, in: $0) }
                }
                if let candidate, let frame = candidate.frame {
                    try await tap(Point(x: frame.centerX, y: frame.centerY))
                    if landing.isLanded { retargeted = candidate.ref }
                }
                guard landing.isLanded else {
                    throw HelperError(TypeFocus.refusal(landing, source: target.source, ref: target.ref, candidate: candidate))
                }
            }
        } else {
            before = try? await fetch()
        }

        var field = before.flatMap { TypeField.find($0, targetRef: targetRef) }
        var cleared: Cleared?
        if ActParams.isTruthy(params["clear"]) {
            let outcome = try await clear(field)
            guard outcome.empty else {
                throw HelperError(
                    "--clear did not empty the field (\(outcome.describe)), so typing now would APPEND to what is "
                        + "still there and report success — refusing. Clear it by hand (`act tap` the field, then "
                        + "the keyboard's own clear) or drop --clear if appending is what you meant")
            }
            cleared = outcome
            field = outcome.field ?? field
        }

        let delay = min(max(Self.int(params["typeDelayMs"]) ?? 0, 0), 2000)
        var via: String
        if Self.isAsciiTypeable(text) {
            _ = try input(["kind": "text", "text": text, "perCharDelayMs": delay])
            via = delay > 0 ? "input text (paced \(delay)ms/char)" : "input text"
        } else {
            try setClipboard(text)
            if let why = try input(["kind": "paste"]) {
                throw HelperError("staged text on clipboard but paste failed: \(why)")
            }
            via = "clipboard paste"
        }

        var out: [String: Any] = ["gesture": "type", "chars": text.utf16.count]
        // Before anything else can move the screen: `--submit` clears or leaves it.
        var last: Snapshot?
        if let field {
            let read = try await readBack(field, typed: text, paced: delay > 0, last: &last)
            out.merge(read.wire) { _, new in new }
            via = read.via ?? via
        } else {
            out["textLanded"] = "unreadable"
            out["textReadback"] = "unavailable:" + TypeField.whyUnreadable(before, targetRef: targetRef)
        }
        out["via"] = via
        if let cleared {
            out["cleared"] = cleared.summary
            out["clearDetail"] = cleared.wire
        }
        if let focus {
            out["focusedVia"] = focus.source
            if let ref = focus.ref { out["ref"] = ref }
            out["focusLanded"] = landing.rawValue
            if let retargeted { out["retargetedTo"] = retargeted }
        }
        // Typing leaves the IME over the bottom of the screen, and the next tap is
        // usually a submit button now under it. Omitted when nothing could say.
        if ActParams.isTruthy(params["submit"]) {
            try await Task.sleep(for: .milliseconds(focusSettleMs))
            var submit = try editorAction()
            if let visible = submit.removeValue(forKey: "keyboardVisible") { out["keyboardVisible"] = visible }
            out["submit"] = submit
        } else {
            if last == nil { last = try? await fetch() }
            if let visible = last?.screen.keyboard?.visible { out["keyboardVisible"] = NSNumber(value: visible) }
        }
        return (out, focus)
    }

    // MARK: - Read-back

    private struct Read {
        var wire: [String: Any]
        /// Replaces the dispatch's `via` when a recovery re-sent the text.
        var via: String?

        static var gone: [String: Any] {
            ["textLanded": "unreadable", "textReadback": "unavailable:" + TypeField.Unavailable.gone]
        }

        static func wire(_ verdict: TypeReadback.Verdict, _ text: String) -> [String: Any] {
            var out: [String: Any] = ["textLanded": verdict.landed.rawValue, "text": text]
            if verdict.landed == .partial || verdict.landed == .dropped { out["landedChars"] = verdict.landedChars }
            return out
        }
    }

    private func readBack(_ field: Node, typed: String, paced: Bool, last: inout Snapshot?) async throws -> Read {
        // A text field publishing no text is EMPTY, not unreadable: agents omit a blank.
        let had = TypeField.value(field) ?? ""
        guard let after = try await settled(field, attempts: Self.readbackAttempts, last: &last, until: { $0 != had }) else {
            return Read(wire: Read.gone)
        }
        let landed = TypeField.value(after) ?? ""
        let verdict = TypeReadback.classify(before: had, after: landed, typed: typed)
        var read = Read(wire: Read.wire(verdict, landed))
        guard TypeReadback.isLoss(verdict.landed) else { return read }
        // The field's own limit explains the loss, and re-sending cannot change it.
        // `>=`: a limit lowered after a prefill leaves more than the field now accepts.
        if let limit = after.maxLength(), limit > 0, landed.utf16.count >= limit {
            read.wire["textLandedReason"] = "at-maxLength(\(limit))"
            return read
        }
        // Re-send once, over the clipboard, which a `TextWatcher` sees as one change.
        // Only into a field that was EMPTY: clearing it then restores what was there.
        // Never for `changed` (the app transforming its input), and never silently.
        guard had.isEmpty, !paced, landed.utf16.count <= Self.maxDeletes else { return read }
        do {
            // Staged first, so a clipboard that cannot be reached costs the field nothing.
            try setClipboard(typed)
        } catch {
            read.wire["recovery"] = "not attempted (the clipboard needs the agent: \(error))"
            return read
        }
        do {
            try deleteBackwards(landed)
            if let why = try input(["kind": "paste"]) { throw HelperError(why) }
        } catch {
            read.wire["recovery"] = "clipboard paste failed (\(error)); the field may hold less than the keys left"
            return read
        }
        guard let again = try await settled(field, attempts: 1, last: &last, until: { _ in true }) else {
            var gone = Read(wire: Read.gone)
            gone.wire["recovery"] = "re-sent over the clipboard, then the field could not be read back"
            return gone
        }
        let text = TypeField.value(again) ?? ""
        let second = TypeReadback.classify(before: "", after: text, typed: typed)
        let partial = verdict.landed == .partial ? " (\(verdict.landedChars)/\(typed.count) chars)" : ""
        read = Read(wire: Read.wire(second, text),
                    via: "clipboard paste (after input text \(verdict.landed.rawValue))")
        read.wire["recovery"] = "\(verdict.landed.rawValue) on the key path\(partial); re-sent over the clipboard"
        return read
    }

    /// The field in a later capture, re-read until its text satisfies `until` or the
    /// attempts run out. Nil when it was never found.
    private func settled(
        _ field: Node, attempts: Int, last: inout Snapshot?, until: (String) -> Bool
    ) async throws -> Node? {
        var found: Node?
        for _ in 0..<attempts {
            try await Task.sleep(for: .milliseconds(readbackSettleMs))
            guard let snapshot = try? await fetch() else { return found }
            last = snapshot
            guard let node = TypeField.refind(snapshot, field) else { return found }
            found = node
            if until(TypeField.value(node) ?? "") { return node }
        }
        return found
    }

    /// Caret to the end, then one DEL per character actually there: a fixed count
    /// would eat the line above.
    private func deleteBackwards(_ text: String) throws {
        _ = try input(["kind": "keyevent", "keys": ["KEYCODE_MOVE_END"]])
        guard !text.isEmpty else { return }
        _ = try input(["kind": "keyevent", "keys": Array(repeating: "KEYCODE_DEL", count: text.utf16.count)])
    }

    // MARK: - Clear

    /// What `--clear` did, and whether the field is provably empty afterwards.
    private struct Cleared {
        var empty = false
        var before: String?
        var after: String?
        var deletes = 0
        var unavailable: String?
        var field: Node?

        var describe: String {
            if let unavailable { return "the field could not be read back: \(unavailable)" }
            guard let after else { return "the field could not be read back" }
            return "it still holds \(after.utf16.count) char(s)"
        }

        /// One token, for the `k=v` display line. The structured form is `wire`. Only
        /// ever shown for a clear that worked; the rest are refused.
        var summary: String { deletes == 0 ? "already-empty" : "emptied(\(deletes)ch)" }

        var wire: [String: Any] {
            var out: [String: Any] = ["emptied": NSNumber(value: empty), "deletes": deletes]
            if let before { out["before"] = before }
            if let after { out["after"] = after }
            return out
        }
    }

    /// Empty the focused field, then read it back. Waits for EMPTY rather than for a
    /// change: a masked DOM input rewrites its value on every delete, and the first
    /// intermediate value read as a failed clear.
    private func clear(_ field: Node?) async throws -> Cleared {
        guard let field else { return Cleared(unavailable: TypeField.Unavailable.noField) }
        guard let before = TypeField.value(field) else {
            return Cleared(unavailable: TypeField.Unavailable.noTextChannel, field: field)
        }
        let count = before.utf16.count
        if count == 0 { return Cleared(empty: true, before: before, after: before, field: field) }
        if count > Self.maxDeletes {
            return Cleared(before: before, after: before,
                           unavailable: "field-too-long (\(count) chars, limit \(Self.maxDeletes))", field: field)
        }
        try deleteBackwards(before)
        var last: Snapshot?
        let node = try await settled(field, attempts: Self.clearAttempts, last: &last, until: \.isEmpty)
        // A field found again with no text is an EMPTY one (agents omit a blank value).
        let after = node.map { TypeField.value($0) ?? "" }
        return Cleared(empty: after?.isEmpty == true, before: before, after: after, deletes: count,
                       unavailable: node == nil ? TypeField.Unavailable.gone : nil, field: node ?? field)
    }

    /// `adb shell input text` silently drops anything outside printable ASCII.
    static func isAsciiTypeable(_ text: String) -> Bool { text.utf8.allSatisfy { (0x20...0x7E).contains($0) } }

    /// A batch step may carry the number as a string.
    private static func int(_ value: Any?) -> Int? { (value as? Int) ?? (value as? String).flatMap { Int($0) } }
}
