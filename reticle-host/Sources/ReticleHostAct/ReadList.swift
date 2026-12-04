import Foundation
import ReticleHostShared
import ReticleProtocol

/// `ui read-list`: read one scrollable list across several screens in one call —
/// drag, settle, read, remove the overlap with the screen before, and stop on
/// evidence. Both platforms run this loop; the platform supplies `fetch` and
/// `drag`, exactly as for `ScrollTo`, whose container choice, travel checks and
/// slow-drag geometry it reuses so the two gestures move a list the same way.
///
/// What it decides is in `ListRead` (ReticleProtocol): which lines a screen holds,
/// how two screens join, and whether the read may call itself `complete`. The list
/// is left where the read stopped.
public struct ReadList {
    public let fetch: SnapshotFetch
    public let drag: (_ from: Point, _ to: Point, _ durationMs: Int, _ screen: Size) async throws -> Void
    public let via: String

    public static let defaultMaxPages = 10

    public init(
        fetch: @escaping SnapshotFetch,
        drag: @escaping (_ from: Point, _ to: Point, _ durationMs: Int, _ screen: Size) async throws -> Void,
        via: String
    ) {
        self.fetch = fetch
        self.drag = drag
        self.via = via
    }

    /// One settled screen of the list.
    struct Screen {
        var container: Node
        var items: [ListRead.Item]
        var settled: Bool
        var size: Size
        /// False when another window held input focus: a drag then lands on
        /// whatever is in front (measured: another app brought forward mid-read
        /// took the drags, and the list read as `unmoved`).
        var focused: Bool = true
    }

    public func run(_ params: [String: Any]) async throws -> [String: Any] {
        let maxPages = max(1, Self.int(params["maxPages"]) ?? Self.defaultMaxPages)
        var continuation: ListRead.Continuation?
        if let token = params["continuation"] as? String {
            guard let decoded = ListRead.Continuation.decode(token) else {
                throw HelperError("read-list: --continuation is not a token this command produced")
            }
            continuation = decoded
        }

        let first = try await fetch()
        guard let found = try ScrollTo.scrollContainer(first, params) else {
            throw HelperError("read-list found no scrollable container on screen" + ScrollTo.scrollHint(first))
        }
        guard let scroll = found.scroll, found.frame != nil else {
            throw HelperError("read-list: '\(Self.name(found))' is not a scroll container (it reports no scroll state)")
        }
        // Pin the container by a handle that survives a re-capture: refs are minted
        // per snapshot, so a ref cannot name the same list on the next screen.
        let handle = (params["container"] as? String) ?? found.testId ?? found.resourceId
        var scoped = params
        if let handle { scoped["container"] = handle }

        let requested = (params["direction"] as? String)?.lowercased() ?? continuation?.direction
        let direction = requested ?? ScrollTo.firstDirection(scroll) ?? "down"
        guard ListRead.directions.contains(direction) else {
            throw HelperError("read-list: unknown --direction '\(requested ?? "")' (down/up/right/left)")
        }
        if let continuation {
            if continuation.direction != direction || continuation.container != handle {
                throw HelperError("read-list: this --continuation was minted for '\(continuation.container ?? "?")' "
                    + "reading \(continuation.direction), not '\(handle ?? Self.name(found))' reading \(direction)")
            }
        }

        // A read that began mid-list says so: `complete` then covers the stretch
        // from the first screen to the end, not lines the list had already passed.
        let fromStart = continuation != nil || !ScrollTo.canScroll(scroll, ListRead.opposite(direction))
        var screen = await settle(first: first, params: scoped, direction: direction)
            ?? Screen(container: found, items: [], settled: false, size: first.screen.size,
                      focused: first.screen.windowFocused != false)
        var pages: [[String: Any]] = []
        var joins: [ListRead.Join] = []
        var unsettled: [Int] = []
        var drags = 0
        var total = 0

        func record(_ s: Screen, join: ListRead.Join?) {
            let fresh = join.map { ListRead.fresh(s.items, $0, direction: direction) } ?? s.items
            var page: [String: Any] = [
                "page": pages.count + 1,
                "items": fresh.map { item -> [String: Any] in
                    var out: [String: Any] = ["text": item.text]
                    if let id = item.testId { out["testId"] = id }
                    return out
                },
            ]
            if let join {
                page["overlap"] = join.overlap
                page["join"] = join.status.rawValue
            }
            if !s.settled { page["settled"] = false; unsettled.append(pages.count + 1) }
            pages.append(page)
            total += fresh.count
        }

        // The first screen joins the continuation's last one. Unmoved is the
        // expected case there (the list stayed where the last call left it), so it
        // is the seam it should be, not a stall.
        if let tail = continuation?.tail {
            let join = ListRead.join(tail, screen.items, direction: direction)
            record(screen, join: join)
            if join.status == .unmoved { pages[pages.count - 1]["join"] = "resumed" }
            if join.status != .unmoved { joins.append(join) }
        } else {
            record(screen, join: nil)
        }

        var stop: ListRead.Stop
        while true {
            if !screen.focused { stop = .unfocused; break }
            guard let travel = screen.container.scroll, ScrollTo.canScroll(travel, direction) else { stop = .end; break }
            if pages.count >= maxPages { stop = .budget; break }
            guard let frame = screen.container.frame else { stop = .lost; break }
            let (from, to) = try ScrollTo.dragPoints(frame, direction)
            try await drag(from, to, 700, screen.size)
            drags += 1
            try? await Task.sleep(for: .seconds(0.35))
            guard let snapshot = try? await fetch(),
                  let next = await settle(first: snapshot, params: scoped, direction: direction) else {
                stop = .lost; break
            }
            let join = ListRead.join(screen.items, next.items, direction: direction)
            screen = next
            if !next.focused { stop = .unfocused; break }
            if join.status == .unmoved { stop = .unmoved; break }
            joins.append(join)
            record(next, join: join)
        }

        let (outcome, reasons) = ListRead.classify(
            stop: stop, joins: joins, unsettledPages: unsettled, fromStart: fromStart, direction: direction)
        var out: [String: Any] = [
            "gesture": "read-list", "via": via, "direction": direction,
            "container": handle ?? Self.name(found),
            "outcome": outcome, "stop": stop.rawValue,
            "pages": pages, "pageCount": pages.count, "itemCount": total, "drags": drags,
            "reasons": reasons,
        ]
        if let travel = screen.container.scroll { out["travel"] = travel.describe() }
        if outcome != "complete", stop != .lost, stop != .unfocused {
            out["continuation"] = ListRead.Continuation(
                direction: direction, container: handle, tail: screen.items
            ).encoded()
        }
        return out
    }

    /// Read the list until two successive reads agree line for line and place for
    /// place — the screen stopped moving — or the budget runs out (`settled=false`).
    /// Nil when the container is not on screen.
    func settle(first: Snapshot, params: [String: Any], direction: String) async -> Screen? {
        func read(_ snapshot: Snapshot) -> Screen? {
            guard let container = (try? ScrollTo.scrollContainer(snapshot, params)) ?? nil else { return nil }
            return Screen(container: container,
                          items: ListRead.items(snapshot, container: container, direction: direction),
                          settled: false, size: snapshot.screen.size,
                          focused: snapshot.screen.windowFocused != false)
        }
        guard var current = read(first) else { return nil }
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(0.2))
            guard let snapshot = try? await fetch(), let fresh = read(snapshot) else { return current }
            if fresh.items == current.items {
                current.settled = true
                current.container = fresh.container
                current.focused = fresh.focused
                return current
            }
            current = fresh
        }
        return current
    }

    static func name(_ node: Node) -> String { node.testId ?? node.resourceId ?? node.ref }

    static func int(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let s = value as? String { return Int(s) }
        return nil
    }
}
