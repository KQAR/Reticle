import Foundation
import Testing
import ReticleProtocol
@testable import ReticleHostAct

/// The `ui read-list` loop against a simulated recycling list: only rows near the
/// viewport are bound, refs are re-minted on every capture (as on a device), and a
/// drag moves the content by the drag's length.
@Suite("ui read-list loop")
struct ReadListTests {
    final class FakeList: @unchecked Sendable {
        let rows: Int
        let rowHeight = 100.0
        let viewport = Rect(x: 0, y: 100, width: 400, height: 500)
        var offset = 0.0
        var dragsMove = true
        var captures = 0
        /// Focus is lost once this many drags have landed.
        var unfocusAfterDrags: Int?
        var drags = 0

        init(rows: Int) { self.rows = rows }

        var maxOffset: Double { max(0, Double(rows) * rowHeight - viewport.height) }

        func snapshot() -> Snapshot {
            captures += 1
            let p = "c\(captures)-"
            var nodes: [Node] = []
            var children: [String] = []
            for i in 0..<rows {
                let y = viewport.y + Double(i) * rowHeight - offset
                // Bound window plus one row of prefetch either side; the rest has no node.
                guard y + rowHeight > viewport.y - rowHeight, y < viewport.y + viewport.height + rowHeight else { continue }
                let ref = p + "row\(i)"
                children.append(ref)
                nodes.append(Node(ref: ref, parentRef: p + "list", kind: .view, typeName: "TextView",
                                  text: "Row \(i)", testId: "list.item\(i)",
                                  frame: Rect(x: 0, y: y, width: 400, height: rowHeight)))
            }
            nodes.append(Node(ref: p + "list", parentRef: p + "w", kind: .view, typeName: "RecyclerView",
                              testId: "list.rows", frame: viewport, children: children,
                              scroll: ScrollInfo(canScrollUp: offset > 0, canScrollDown: offset < maxOffset)))
            nodes.append(Node(ref: p + "w", parentRef: "r0", kind: .window, typeName: "DecorView",
                              frame: Rect(x: 0, y: 0, width: 400, height: 800), children: [p + "list"]))
            nodes.append(Node(ref: "r0", kind: .application, typeName: "Application", children: [p + "w"]))
            var screen = ScreenInfo(size: Size(width: 400, height: 800), density: 1)
            if let limit = unfocusAfterDrags, drags >= limit { screen.windowFocused = false }
            return Snapshot(capturedAtMillis: 0, platform: "android", screen: screen,
                            rootRef: "r0", nodes: Dictionary(uniqueKeysWithValues: nodes.map { ($0.ref, $0) }))
        }

        func reader() -> ReadList {
            ReadList(fetch: { self.snapshot() },
                     drag: { from, to, _, _ in
                         self.drags += 1
                         guard self.dragsMove else { return }
                         self.offset = min(self.maxOffset, max(0, self.offset + (from.y - to.y)))
                     },
                     via: "fake")
        }
    }

    private func texts(_ r: [String: Any]) -> [String] {
        ((r["pages"] as? [[String: Any]]) ?? []).flatMap { page in
            ((page["items"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
        }
    }

    @Test func readsEveryRowOnceAndEndsOnTheContainersOwnReport() async throws {
        let list = FakeList(rows: 20)
        let r = try await list.reader().run([:])
        #expect(texts(r) == (0..<20).map { "Row \($0)" })
        #expect(r["outcome"] as? String == "complete")
        #expect(r["stop"] as? String == "end")
        #expect(r["continuation"] == nil)
        #expect((r["reasons"] as? [String]) == [])
    }

    @Test func aBudgetStopCarriesAContinuationThatResumesWithoutRepeats() async throws {
        let list = FakeList(rows: 20)
        let first = try await list.reader().run(["maxPages": 2])
        #expect(first["outcome"] as? String == "partial")
        let token = try #require(first["continuation"] as? String)
        let second = try await list.reader().run(["continuation": token])
        #expect(second["outcome"] as? String == "complete")
        #expect(texts(first) + texts(second) == (0..<20).map { "Row \($0)" })
    }

    @Test func aDragThatGoesNowhereIsUnknowableNotAnEnd() async throws {
        let list = FakeList(rows: 20)
        list.dragsMove = false
        let r = try await list.reader().run([:])
        #expect(r["outcome"] as? String == "unknowable")
        #expect(r["stop"] as? String == "unmoved")
        #expect(r["continuation"] != nil)
    }

    @Test func startingMidListSaysSo() async throws {
        let list = FakeList(rows: 20)
        list.offset = 800
        let r = try await list.reader().run([:])
        #expect(r["outcome"] as? String == "complete")
        #expect(((r["reasons"] as? [String]) ?? []).first?.hasPrefix("start:") == true)
        #expect(texts(r).last == "Row 19")
    }

    @Test func readingUpReturnsEarlierRowsInDocumentOrderPerPage() async throws {
        let list = FakeList(rows: 20)
        list.offset = list.maxOffset
        let r = try await list.reader().run(["direction": "up"])
        #expect(r["outcome"] as? String == "complete")
        #expect(Set(texts(r)) == Set((0..<20).map { "Row \($0)" }))
        #expect(texts(r).count == 20)
    }

    @Test func losingInputFocusStopsTheReadBeforeAnotherDrag() async throws {
        // Measured on a device: another app came forward mid-read and took the
        // drags. The read must stop at the first unfocused screen, not drag on.
        let list = FakeList(rows: 20)
        list.unfocusAfterDrags = 1
        let r = try await list.reader().run([:])
        #expect(r["stop"] as? String == "unfocused")
        #expect(r["outcome"] as? String == "unknowable")
        #expect(list.drags == 1)
    }
}
