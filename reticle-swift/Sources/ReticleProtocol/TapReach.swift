import Foundation

/// Where a tap on a node can actually land: the part of its frame that is still
/// on screen and not cut away by a clipping ancestor.
///
/// A node's frame is its LAYOUT box, and its centre is only the right aim while the
/// whole box is visible. Measured twice: a row laid out below the bottom of the
/// display whose tap was dispatched at `y=2468` on a 2412px screen, and a row
/// scrolled under a sheet's sticky header whose full unclipped rect sent the touch
/// to the page behind. Both reported `settled=1`.
///
/// One implementation, for both platforms, pinned by
/// reticle-protocol/fixtures/tap-reach.cases.json.
public enum TapReach {

    /// Why a tap cannot reach a target at all.
    public static let unreachableOffScreen = "off-screen"
    public static let unreachableClipped = "clipped"

    /// The tap point for a ref, plus what had to be taken into account.
    public struct Reach: Equatable, Sendable {
        /// Nil when the node is unreachable; `reason` then says which way.
        public var point: Point?
        /// The reachable rect, or nil when there is none.
        public var rect: Rect?
        /// True when `point` is NOT the frame's own centre.
        public var adjusted: Bool
        /// `off-screen` / `clipped`, or nil when the target is reachable.
        public var reason: String?
        /// The clipping ancestor, when the frame was cut by one.
        public var by: String?

        public init(
            point: Point?, rect: Rect?, adjusted: Bool, reason: String? = nil, by: String? = nil
        ) {
            self.point = point
            self.rect = rect
            self.adjusted = adjusted
            self.reason = reason
            self.by = by
        }

        /// The sentence a caller gets, ending in the command that fixes it.
        public func explain(_ ref: String) -> String {
            switch reason {
            case TapReach.unreachableOffScreen:
                return "\(ref) is laid out off screen, so a tap at its centre lands outside the "
                    + "display — bring it into view first with `act scroll-to`"
            case TapReach.unreachableClipped:
                return "\(ref) is fully clipped by \(by ?? "an ancestor"), so no part of it can "
                    + "receive a touch — scroll it into its container's viewport with `act scroll-to`"
            default:
                return "\(ref) is only partly visible" + (by.map { " (clipped by \($0))" } ?? "")
                    + ", so the tap aims at the visible part rather than at the frame's centre"
            }
        }
    }

    /// Does this node clip what is drawn inside it? Deliberately narrow — a scroll
    /// container, a DOM element whose `overflow` is not `visible`, a window. An
    /// ordinary layout container is not assumed to: Android views can draw outside
    /// their parent (`clipChildren=false`), and a false positive MOVES a tap that
    /// was landing correctly, which is worse than the miss it prevents.
    private static func clips(_ node: Node, screen: Rect) -> Bool {
        if node.scroll != nil { return true }
        // A full-screen window and the screen are the same cut, and naming the window
        // for it sends the caller looking for a container that is not the problem.
        if node.kind == .window {
            guard let frame = node.frame else { return false }
            return frame.width < screen.width || frame.height < screen.height
        }
        for key in ["domStyleOverflowX", "domStyleOverflowY"] {
            if case .text(let value)? = node.custom[key], value != "visible" { return true }
        }
        return false
    }

    /// How much of a cut is no cut at all, in device pixels. Fractional DOM rects plus
    /// a rect rebuilt as `x + width - x` are not exact in binary floating point, so a
    /// containing ancestor came back as a clipper. Measured on a consent screen: a
    /// button at `x=473.6170277913412 w=361.8677083333333`, wholly inside its WebView,
    /// was called `only partly visible (clipped by that WebView)` while its tap went to
    /// its exact centre. Half a pixel cannot move a tap.
    private static let clipEpsilon = 0.5

    /// Does `outer` contain `inner`, up to `clipEpsilon` on each edge?
    private static func contains(_ outer: Rect, _ inner: Rect) -> Bool {
        outer.x <= inner.x + clipEpsilon
            && outer.y <= inner.y + clipEpsilon
            && outer.x + outer.width >= inner.x + inner.width - clipEpsilon
            && outer.y + outer.height >= inner.y + inner.height - clipEpsilon
    }

    private static func intersect(_ a: Rect, _ b: Rect) -> Rect? {
        // Identity, not arithmetic, when nothing is actually cut — see clipEpsilon.
        if contains(b, a) { return a }
        let left = max(a.x, b.x)
        let top = max(a.y, b.y)
        let right = min(a.x + a.width, b.x + b.width)
        let bottom = min(a.y + a.height, b.y + b.height)
        if right <= left || bottom <= top { return nil }
        return Rect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Where a tap on `ref` can land in `snapshot`.
    public static func of(_ snapshot: Snapshot, ref: String) -> Reach? {
        guard let node = snapshot.nodes[ref], let frame = node.frame else { return nil }
        let screen = Rect(
            x: 0, y: 0, width: snapshot.screen.size.width, height: snapshot.screen.size.height
        )
        // Screen first, and on the RAW frame: a node laid out past the bottom of the
        // display is off screen, not "clipped by the window".
        if intersect(frame, screen) == nil {
            return Reach(point: nil, rect: nil, adjusted: true, reason: unreachableOffScreen)
        }
        var rect: Rect? = frame
        var clipper: String?
        var current = node.parentRef.flatMap { snapshot.nodes[$0] }
        var seen = Set<String>()
        while let ancestor = current, !seen.contains(ancestor.ref) {
            seen.insert(ancestor.ref)
            if let bounds = ancestor.frame, clips(ancestor, screen: screen) {
                let next = rect.flatMap { intersect($0, bounds) }
                if next != rect { clipper = ancestor.ref }
                rect = next
                if rect == nil { break }
            }
            current = ancestor.parentRef.flatMap { snapshot.nodes[$0] }
        }
        guard let clipped = rect else {
            return Reach(point: nil, rect: nil, adjusted: true, reason: unreachableClipped, by: clipper)
        }
        guard let onScreen = intersect(clipped, screen) else {
            return Reach(point: nil, rect: nil, adjusted: true, reason: unreachableOffScreen, by: clipper)
        }
        let adjusted = onScreen != frame
        return Reach(
            point: Point(x: onScreen.centerX, y: onScreen.centerY),
            rect: onScreen,
            adjusted: adjusted,
            by: adjusted ? clipper : nil
        )
    }
}
