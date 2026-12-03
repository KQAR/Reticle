import XCTest
@testable import ReticleProtocol

/// `ui read-list`'s decisions — a screen's lines, how two screens join, and what the
/// whole read may claim — driven by reticle-protocol/fixtures/list-read.cases.json.
final class ListReadContractTests: XCTestCase {
    private struct ItemsCase: Decodable {
        var name: String
        var container: String
        var direction: String
        var snapshot: Snapshot
        var items: [[String?]]
    }

    private struct JoinCase: Decodable {
        var name: String
        var direction: String
        var previous: [ListRead.Item]
        var next: [ListRead.Item]
        var status: String
        var overlap: Int
        var fresh: [String]
    }

    private struct ClassifyCase: Decodable {
        var name: String
        var stop: ListRead.Stop
        var joins: [ListRead.JoinStatus]
        var overlaps: [Int]?
        var unsettledPages: [Int]?
        var fromStart: Bool?
        var direction: String?
        var outcome: String
        var reasons: [String]
    }

    private struct Cases: Decodable {
        var items: [ItemsCase]
        var join: [JoinCase]
        var classify: [ClassifyCase]
    }

    private func load() throws -> Cases {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("reticle-protocol/fixtures/list-read.cases.json"))
        return try ReticleJSON.decode(Cases.self, from: data)
    }

    func testItems() throws {
        for c in try load().items {
            let container = try XCTUnwrap(c.snapshot.nodes[c.container], c.name)
            let got = ListRead.items(c.snapshot, container: container, direction: c.direction).map { [$0.text, $0.testId] }
            XCTAssertEqual(got, c.items, c.name)
        }
    }

    func testJoin() throws {
        for c in try load().join {
            let join = ListRead.join(c.previous, c.next, direction: c.direction)
            XCTAssertEqual(join.status.rawValue, c.status, c.name)
            XCTAssertEqual(join.overlap, c.overlap, c.name)
            XCTAssertEqual(ListRead.fresh(c.next, join, direction: c.direction).map(\.text), c.fresh, c.name)
        }
    }

    func testClassify() throws {
        for c in try load().classify {
            let joins = c.joins.enumerated().map { i, status in
                ListRead.Join(status: status, overlap: c.overlaps?[i] ?? 1)
            }
            let (outcome, reasons) = ListRead.classify(
                stop: c.stop, joins: joins, unsettledPages: c.unsettledPages ?? [],
                fromStart: c.fromStart ?? true, direction: c.direction ?? "down"
            )
            XCTAssertEqual(outcome, c.outcome, c.name)
            XCTAssertEqual(reasons, c.reasons, c.name)
        }
    }

    func testContinuationRoundTrips() {
        let token = ListRead.Continuation(
            direction: "down", container: "list.rows",
            tail: [.init(text: "Row 9 / ünïcode", testId: "list.item9", frame: Rect(x: 0, y: 1, width: 2, height: 3))]
        )
        XCTAssertEqual(ListRead.Continuation.decode(token.encoded()), token)
        XCTAssertFalse(token.encoded().contains("="))
        XCTAssertNil(ListRead.Continuation.decode("not a token"))
    }
}
