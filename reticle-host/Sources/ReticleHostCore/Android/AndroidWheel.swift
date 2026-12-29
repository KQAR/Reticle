import Foundation
import ReticleHostAct
import ReticleHostShared
import ReticleProtocol

/// `act wheel`: move a wheel column onto a value, by converging on the wheel's own
/// reading rather than by calibrating pixels. Android only: an iOS `UIPickerView`'s
/// visible rows are real nodes.
///
/// The flow this exists for, measured on a real date picker: the wheel's candidate
/// values are painted onto its canvas, so `--label "1995"` has nothing to resolve and
/// `act scroll-to` can never converge. What was left was measuring the row pitch in a
/// screenshot, swiping a hand-derived distance, and looking again.
///
/// With the wheel publishing its own state (`wheelValue`, `wheelIndex`,
/// `wheelRowHeightPx`) the loop closes without pixels: aim a swipe at the rows still
/// between here and the target, re-read, repeat. The pitch makes the FIRST swipe
/// roughly right; the re-read makes the result true, so an estimated pitch costs an
/// extra iteration rather than a wrong answer.
///
/// What it refuses, by name rather than by silence:
///  - a wheel that publishes nothing (`wheel:opaque`): there is no reading to converge
///    on, so a loop could only report a success it cannot check;
///  - a value the wheel does not offer, when the label set is known;
///  - a wheel that stops moving before it arrives, reported with where it stopped.
struct AndroidWheel {
    let fetch: SnapshotFetch
    let swipe: (_ from: Point, _ to: Point, _ durationMs: Int) async throws -> Void
    /// Let the wheel settle and commit before re-reading. A parameter only for tests.
    var settleMs = 350

    /// Swipe budget. A 120-value year wheel needs ~8 at ten rows a swipe.
    static let maxSwipes = 16
    /// Slow, like `scroll-to`: a flick keeps moving after the gesture returns.
    static let swipeDurationMs = 500
    /// How much of the SCREEN one swipe may travel. The drag starts inside the column —
    /// that is what makes the wheel the target — and may end outside it: a pointer keeps
    /// being tracked by the view that captured it. Bounded by the column (473px tall,
    /// 157px pitch) a swipe moved one row and 09 -> 17 took eight; bounded by the screen
    /// it moves several.
    static let travelFraction = 0.6
    /// Keep the drag this far from the screen's top and bottom, so the system does not
    /// read it as an edge swipe.
    static let edgeMarginPx = 200.0

    func run(_ params: [String: Any]) async throws -> [String: Any] {
        let wantedValue = params["to"] as? String
        let wantedIndex = (params["toIndex"] as? String).flatMap(Int.init)
        guard wantedValue != nil || wantedIndex != nil else {
            throw HelperError("act wheel needs a target: --to \"<value>\" (the label the wheel shows) or --to-index <n>")
        }
        var snapshot = try await fetch()
        var wheel = try Self.resolve(snapshot, params)
        let facts = try Self.factsOrRefuse(wheel)
        let target = try Self.targetIndex(wheel, facts, value: wantedValue, index: wantedIndex)
        guard let frame = wheel.frame else {
            throw HelperError("act wheel: \(wheel.ref) has no frame to swipe inside")
        }
        guard let pitch = wheel.wheelRowHeightPx(), pitch > 0 else {
            throw HelperError("act wheel: \(Self.name(wheel)) publishes no row pitch, so a swipe distance cannot be "
                + "derived. Drive it with `act swipe` and take the app's own committed state as the verdict.")
        }
        let travel = max(Double(pitch), (snapshot.screen.size.height - 2 * Self.edgeMarginPx) * Self.travelFraction)
        let rowsPerSwipe = max(1, Int(travel / Double(pitch)))

        var current = facts.index
        var swipes = 0
        var stalled = 0
        while current != target {
            if swipes >= Self.maxSwipes {
                throw HelperError("act wheel gave up after \(swipes) swipe(s): \(Self.name(wheel)) is on "
                    + "\"\(wheel.wheelValue() ?? "?")\" (index \(current)) and the target is index \(target). "
                    + "Raise the distance by driving it in steps, or check that the wheel is not "
                    + "being re-set by the app between swipes.")
            }
            let remaining = target - current
            let (from, to) = Self.swipePoints(
                frame, screenHeight: snapshot.screen.size.height,
                rows: min(abs(remaining), rowsPerSwipe), forward: remaining > 0, pitch: pitch)
            try await swipe(from, to, Self.swipeDurationMs)
            swipes += 1
            try await Task.sleep(for: .milliseconds(settleMs))

            snapshot = try await fetch()
            guard let again = Self.refind(snapshot, wheel) else {
                throw HelperError("act wheel: \(Self.name(wheel)) left the tree mid-run after \(swipes) swipe(s)")
            }
            wheel = again
            guard let moved = wheel.wheelIndex() else {
                throw HelperError("act wheel: \(Self.name(wheel)) stopped publishing its index after \(swipes) swipe(s)")
            }
            stalled = moved == current ? stalled + 1 : 0
            if stalled >= 2 {
                throw HelperError("act wheel: \(Self.name(wheel)) did not move on the last \(stalled) swipe(s) and is "
                    + "still on \"\(wheel.wheelValue() ?? "?")\" (index \(current) of \(facts.min)..\(facts.max)). "
                    + "It is at its end, or the app is holding it there — this is where the wheel "
                    + "is, not a tool timeout.")
            }
            current = moved
        }

        var out: [String: Any] = [
            "gesture": "wheel", "ref": wheel.ref, "from": facts.value, "value": wheel.wheelValue() ?? "?",
            "index": current, "swipes": swipes, "rowsPerSwipe": rowsPerSwipe, "pitchPx": pitch,
        ]
        // An estimated pitch means the first swipe was a guess the re-read corrected; say
        // so, since it explains an extra swipe in the count.
        if wheel.wheelRowHeightEstimated() { out["pitchEstimated"] = NSNumber(value: true) }
        return out
    }

    /// The wheel's published state.
    struct Facts { let value: String, index: Int, min: Int, max: Int }

    static func factsOrRefuse(_ wheel: Node) throws -> Facts {
        guard let value = wheel.wheelValue(), let index = wheel.wheelIndex(),
              let min = wheel.wheelMin(), let max = wheel.wheelMax() else {
            throw HelperError("act wheel needs a wheel that publishes its own value, and \(name(wheel)) publishes "
                + "none (`wheel:opaque` — a self-drawn column paints every value onto its canvas and "
                + "exposes no adapter). There is nothing to converge on, so this would report a "
                + "success it cannot check. Drive it with `act swipe` along the column and take the "
                + "app's own committed state as the verdict.")
        }
        return Facts(value: value, index: index, min: min, max: max)
    }

    /// Which index the caller asked for, refusing a value the wheel does not offer.
    static func targetIndex(_ wheel: Node, _ facts: Facts, value: String?, index: Int?) throws -> Int {
        if let index {
            guard index >= facts.min, index <= facts.max else {
                throw HelperError("act wheel --to-index \(index) is outside the range of \(name(wheel)), "
                    + "which is \(facts.min)..\(facts.max).")
            }
            return index
        }
        let wanted = value ?? ""
        let items = wheel.wheelItems()
        guard !items.isEmpty else {
            throw HelperError("act wheel --to \"\(wanted)\": \(name(wheel)) publishes no item labels, so a value "
                + "cannot be turned into a position. Use --to-index <n> (its range is "
                + "\(facts.min)..\(facts.max), currently \(facts.index) = \"\(facts.value)\").")
        }
        if let position = items.firstIndex(of: wanted)
            ?? items.firstIndex(where: { $0.lowercased() == wanted.lowercased() }) {
            return facts.min + position
        }
        let tail: String
        if let truncated = wheel.wheelItemsTruncated() {
            tail = " The capture carries only the first \(items.count) of \(items.count + truncated) labels, "
                + "so the value may be further down — use --to-index."
        } else {
            tail = " It offers: \(items.prefix(12).joined(separator: ", "))\(items.count > 12 ? ", …" : "")."
        }
        throw HelperError("act wheel: \(name(wheel)) has no value \"\(wanted)\".\(tail)")
    }

    /// The swipe that moves `rows` values. `forward` means towards a HIGHER index, which
    /// on a wheel means dragging UP the column. The START must be inside the column; the
    /// END may leave it (see `travelFraction`).
    static func swipePoints(
        _ frame: Rect, screenHeight: Double, rows: Int, forward: Bool, pitch: Int
    ) -> (Point, Point) {
        let half = Double(rows * pitch / 2) * (forward ? 1 : -1)
        func clamp(_ y: Double, _ low: Double, _ high: Double) -> Double { max(low, min(high, y)) }
        return (
            Point(x: frame.centerX, y: clamp(frame.centerY + half, frame.y + 1, frame.y + frame.height - 1)),
            Point(x: frame.centerX, y: clamp(frame.centerY - half, edgeMarginPx, screenHeight - edgeMarginPx))
        )
    }

    /// Refs are per-capture, so the wheel is re-found by id, then by its frame.
    static func refind(_ snapshot: Snapshot, _ wheel: Node) -> Node? {
        func only(_ matches: (Node) -> Bool) -> Node? {
            let found = snapshot.nodes.values.filter(matches)
            return found.count == 1 ? found.first : nil
        }
        if let id = wheel.testId, let node = only({ $0.testId == id }) { return node }
        if let id = wheel.resourceId, let node = only({ $0.resourceId == id && $0.suspectedWheel }) { return node }
        if let frame = wheel.frame, let node = snapshot.nodes.values.first(where: {
            $0.suspectedWheel && $0.frame?.x == frame.x && $0.frame?.y == frame.y
        }) { return node }
        return snapshot.nodes[wheel.ref].flatMap { $0.suspectedWheel ? $0 : nil }
    }

    /// Resolve the way every other gesture does, then take the NODE: a wheel is
    /// addressed as a whole column, not as a point.
    static func resolve(_ snapshot: Snapshot, _ params: [String: Any]) throws -> Node {
        let selector = ActParams.selector(params)
        guard let resolved = try SelectorResolution.resolve(
            snapshot: snapshot, semantic: SemanticTree.build(from: snapshot), selector: selector
        ) else { throw HelperError(SelectorDiagnostics.nodeMiss(snapshot, selector)) }
        guard let node = resolved.ref.flatMap({ snapshot.nodes[$0] }) else {
            throw HelperError("act wheel resolved '\(selector.describe())' to a point but not to a node, so there is "
                + "no wheel to read. Name the column itself (--test-id / --resource-id).")
        }
        guard node.suspectedWheel else {
            throw HelperError("act wheel: \(name(node)) is not a wheel column (no wheel marker in `ui compact`). "
                + "For a dropdown use `act tap` on the row; for a list use `act scroll-to`.")
        }
        return node
    }

    private static func name(_ node: Node) -> String { "'\(node.testId ?? node.resourceId ?? node.ref)'" }
}
