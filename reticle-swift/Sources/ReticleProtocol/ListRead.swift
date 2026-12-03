import Foundation

/// `ui read-list`: the pure half of reading a long list across several screens —
/// what one screen of the list says, how two adjacent screens overlap, and what the
/// read as a whole may claim. The host runs the drags (`ReadList` in
/// ReticleHostAct, both platforms); everything decided here is pinned by
/// `reticle-protocol/fixtures/list-read.cases.json`.
///
/// Why the overlap is matched on text AND geometry. A recycling list reuses its
/// row views, so a node's identity (ref, view class, even the view object) says
/// nothing about which row it shows; text is what travels with the data. Text alone
/// is not enough either: two rows may legitimately carry the same label, and then a
/// suffix/prefix match on labels has more than one answer. A real scroll moves every
/// row it kept by the same distance, so a candidate overlap is accepted only when
/// every matched pair shifted by one consistent, forward amount. When more than one
/// candidate survives that, the join says `ambiguous` instead of picking quietly.
public enum ListRead {
    /// One text line on a screen of the list.
    public struct Item: Codable, Sendable, Equatable {
        public var text: String
        /// The node's own test id, else the nearest one between it and the
        /// container — on a recycler that is the row's id, which travels with the
        /// data rather than with the recycled holder.
        public var testId: String?
        public var frame: Rect

        public init(text: String, testId: String? = nil, frame: Rect) {
            self.text = text
            self.testId = testId
            self.frame = frame
        }

        var key: String { text + "\u{1F}" + (testId ?? "") }
    }

    /// How a screen joins the one before it.
    public enum JoinStatus: String, Codable, Sendable {
        /// A contiguous overlap with one consistent shift: `overlap` lines removed.
        case overlap
        /// The labels matched more than one way (or matched with inconsistent
        /// shifts): the largest match was removed, and the read is not complete.
        case ambiguous
        /// Nothing in common: content between the two screens may have been skipped.
        case gap
        /// The same lines at the same places: the list did not move.
        case unmoved
    }

    public struct Join: Codable, Sendable, Equatable {
        public var status: JoinStatus
        public var overlap: Int
        /// How far the kept rows moved, along the read direction.
        public var shift: Double?

        public init(status: JoinStatus, overlap: Int, shift: Double? = nil) {
            self.status = status
            self.overlap = overlap
            self.shift = shift
        }
    }

    public static let directions: Set<String> = ["down", "up", "right", "left"]

    /// Within this many px/pt, two positions are the same place.
    static let tolerance = 2.0

    // MARK: - One screen

    /// The visible text lines inside `container`, in document order along the read
    /// axis. A line is the deepest text-bearing node of its branch (a row's text,
    /// not the row's concatenation of it, and never the scroll host's own text);
    /// hidden subtrees and nodes entirely outside the container's frame are not on
    /// this screen. Two lines with the same text over the same place are one line
    /// seen twice (a UIKit label and its accessibility element).
    public static func items(_ snapshot: Snapshot, container: Node, direction: String) -> [Item] {
        guard let bounds = container.frame else { return [] }
        var out: [Item] = []
        func collect(_ ref: String, inheritedId: String?, depth: Int) -> Bool {
            guard depth < 128, let node = snapshot.nodes[ref], node.isVisible,
                  !isChrome(node) else { return false }
            let id = node.testId ?? inheritedId
            var below = false
            for child in node.children where collect(child, inheritedId: id, depth: depth + 1) { below = true }
            if below { return true }
            guard let text = label(node), let frame = node.frame, overlaps(frame, bounds) else { return false }
            out.append(Item(text: text, testId: id, frame: frame))
            return true
        }
        for child in container.children { _ = collect(child, inheritedId: nil, depth: 0) }

        let vertical = isVertical(direction)
        out.sort {
            vertical
                ? ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x)
                : ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y)
        }
        var kept: [Item] = []
        for item in out {
            if let i = kept.firstIndex(where: { $0.text == item.text && sameSpot($0.frame, item.frame) }) {
                if kept[i].testId == nil { kept[i].testId = item.testId }
                continue
            }
            kept.append(item)
        }
        return kept
    }

    /// The scroll host's own furniture, not a line of the list. UIKit's scroll
    /// indicator is a subview of the scroll view with an accessibility label
    /// ("Vertical scroll bar, 5 pages"), and it moves AGAINST the content — kept as
    /// a line, it broke every seam of a SwiftUI `List` read (measured, iOS 26.3
    /// simulator). Android draws its scroll bars, so they are no nodes there.
    static func isChrome(_ node: Node) -> Bool {
        node.typeName.hasSuffix("ScrollIndicator")
    }

    static func label(_ node: Node) -> String? {
        for candidate in [node.text, node.contentDescription] {
            let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    static func overlaps(_ a: Rect, _ b: Rect) -> Bool {
        a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
    }

    /// More than half of the smaller rect is shared.
    static func sameSpot(_ a: Rect, _ b: Rect) -> Bool {
        let w = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
        let h = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
        guard w > 0, h > 0 else { return false }
        return w * h * 2 > min(a.width * a.height, b.width * b.height)
    }

    public static func opposite(_ direction: String) -> String {
        switch direction {
        case "down": return "up"
        case "up": return "down"
        case "right": return "left"
        default: return "right"
        }
    }

    static func isVertical(_ direction: String) -> Bool { direction == "down" || direction == "up" }
    static func isForward(_ direction: String) -> Bool { direction == "down" || direction == "right" }

    // MARK: - Two screens

    /// How `next` joins `previous` after one drag `direction`.
    public static func join(_ previous: [Item], _ next: [Item], direction: String) -> Join {
        let forward = isForward(direction)
        let vertical = isVertical(direction)
        // Reading backwards (up/left) is the same problem mirrored: reverse both
        // screens so the overlap is always previous's tail against next's head.
        let p = forward ? previous : previous.reversed()
        let n = forward ? next : next.reversed()
        func pos(_ item: Item) -> Double { vertical ? item.frame.y : item.frame.x }
        func shifts(_ k: Int) -> [Double] {
            zip(p.suffix(k), n.prefix(k)).map { (forward ? 1 : -1) * (pos($0) - pos($1)) }
        }

        if p.map(\.key) == n.map(\.key), shifts(p.count).allSatisfy({ abs($0) <= tolerance }) {
            return Join(status: .unmoved, overlap: n.count, shift: 0)
        }
        var keyMatches: [Int] = []
        var consistent: [(k: Int, shift: Double)] = []
        for k in stride(from: min(p.count, n.count), through: 1, by: -1)
        where p.suffix(k).map(\.key) == n.prefix(k).map(\.key) {
            keyMatches.append(k)
            let s = shifts(k)
            if s[0] > tolerance, s.allSatisfy({ abs($0 - s[0]) <= tolerance }) { consistent.append((k, s[0])) }
        }
        if consistent.count == 1 { return Join(status: .overlap, overlap: consistent[0].k, shift: consistent[0].shift) }
        if let best = consistent.first { return Join(status: .ambiguous, overlap: best.k, shift: best.shift) }
        if let best = keyMatches.first { return Join(status: .ambiguous, overlap: best) }
        return Join(status: .gap, overlap: 0)
    }

    /// The lines of `next` that the previous screen did not already hold, in
    /// document order.
    public static func fresh(_ next: [Item], _ join: Join, direction: String) -> [Item] {
        let k = min(join.overlap, next.count)
        return isForward(direction) ? Array(next.dropFirst(k)) : Array(next.dropLast(k))
    }

    // MARK: - The whole read

    /// Why the read stopped.
    public enum Stop: String, Codable, Sendable {
        /// The container itself reports no further travel in the read direction.
        case end
        /// `--max-pages` ran out while the container still reported travel.
        case budget
        /// A drag left the list where it was although the container still reports
        /// travel — the drag went nowhere, or the travel report is wrong.
        case unmoved
        /// The container could no longer be found after a drag.
        case lost
        /// Another window held input focus (a system prompt, another app brought
        /// forward): the read stopped rather than drag a screen it cannot see.
        case unfocused
    }

    /// `complete` only when the container's own travel report says the end was
    /// reached AND every screen joined the last by a clean overlap AND every screen
    /// settled. `partial` when the budget ran out on an otherwise clean read: a
    /// continuation carries on. Anything else is `unknowable` — stopping without
    /// evidence of the end, or a join that may have skipped or dropped lines, is not
    /// an observation an agent may read as "the list holds exactly these".
    ///
    /// `fromStart: false` (the list could already scroll back when the read began)
    /// adds a reason without changing the outcome: `complete` then means "from the
    /// first screen to the end", and the agent must not read it as the whole list.
    public static func classify(
        stop: Stop, joins: [Join], unsettledPages: [Int] = [], fromStart: Bool = true, direction: String = "down"
    ) -> (outcome: String, reasons: [String]) {
        var reasons: [String] = []
        if !fromStart {
            reasons.append("start: the list could still scroll \(opposite(direction)) when the read began, so lines before page 1 were not read")
        }
        switch stop {
        case .end: break
        case .budget: reasons.append("budget: --max-pages ran out while the list still reported travel")
        case .unmoved: reasons.append("unmoved: a drag left the list where it was although it still reported travel")
        case .lost: reasons.append("lost: the container was no longer on screen after a drag")
        case .unfocused: reasons.append("unfocused: another window held input focus, so the read stopped instead of dragging")
        }
        // Page numbers: the join at index i is the seam above page i + 2.
        for (i, join) in joins.enumerated() {
            switch join.status {
            case .gap: reasons.append("gap: page \(i + 2) shares no line with page \(i + 1), so lines between them may be missing")
            case .ambiguous: reasons.append("ambiguous: page \(i + 2)'s overlap with page \(i + 1) matched more than one way; \(join.overlap) line(s) were removed on the largest match")
            case .overlap, .unmoved: break
            }
        }
        for page in unsettledPages { reasons.append("unsettled: page \(page) was still changing when it was read") }
        let clean = joins.allSatisfy { $0.status == .overlap || $0.status == .unmoved } && unsettledPages.isEmpty
        if stop == .end, clean { return ("complete", reasons) }
        if stop == .budget, clean { return ("partial", reasons) }
        return ("unknowable", reasons)
    }

    // MARK: - Continuation

    /// Where a read stopped: the last screen it saw, so the next call can join its
    /// first screen to it exactly as it would have joined the next drag. Opaque to
    /// the caller, stateless here — base64url JSON.
    public struct Continuation: Codable, Sendable, Equatable {
        public var direction: String
        public var container: String?
        public var tail: [Item]

        public init(direction: String, container: String?, tail: [Item]) {
            self.direction = direction
            self.container = container
            self.tail = tail
        }

        public func encoded() -> String {
            let data = (try? JSONEncoder().encode(self)) ?? Data()
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        public static func decode(_ token: String) -> Continuation? {
            var b64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 { b64 += "=" }
            guard let data = Data(base64Encoded: b64) else { return nil }
            return try? JSONDecoder().decode(Continuation.self, from: data)
        }
    }
}
