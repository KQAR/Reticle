import Foundation
import ReticleProtocol
import Testing
@testable import ReticleHostCore
@testable import ReticleHostShared

/// `act wheel` over a simulated 24-value column: 10 px rows on a 1000 px screen, so
/// one swipe may travel (1000 - 400) * 0.6 = 360 px = 36 rows, clamped to what the
/// column and the screen margins leave.
struct AndroidWheelTests {
    /// A wheel that moves by exactly what the swipe asked for, up to `limit`.
    private final class FakeWheel: @unchecked Sendable {
        var index: Int
        var limit = 23
        var stuck = false
        var publishes = true
        var labels = (0...23).map { String(format: "%02d", $0) }
        private(set) var swipes: [(from: Point, to: Point)] = []
        init(at index: Int) { self.index = index }

        func swipe(_ from: Point, _ to: Point) {
            swipes.append((from, to))
            if !stuck { index = max(0, min(limit, index + Int(((from.y - to.y) / 10).rounded()))) }
        }

        func snapshot() -> Snapshot {
            var custom: [String: MetadataValue] = [:]
            if publishes {
                custom = ["wheelValue": .text(String(format: "%02d", index)), "wheelIndex": .integer(Int64(index)),
                          "wheelMin": .integer(0), "wheelMax": .integer(23), "wheelRowHeightPx": .integer(10)]
                if !labels.isEmpty { custom["wheelItems"] = .text(labels.joined(separator: ",")) }
            }
            // A new ref per capture, as on a device.
            let ref = "w\(swipes.count)"
            return Snapshot(
                capturedAtMillis: 0, platform: "android",
                screen: ScreenInfo(size: Size(width: 400, height: 1000), density: 1), rootRef: "r0",
                nodes: [
                    "r0": Node(ref: "r0", kind: .application, typeName: "App", children: [ref, "b"]),
                    ref: Node(ref: ref, parentRef: "r0", kind: .view, typeName: "NumberPicker", testId: "hour",
                              frame: Rect(x: 0, y: 400, width: 100, height: 200), custom: custom, suspectedWheel: true),
                    "b": Node(ref: "b", parentRef: "r0", kind: .view, typeName: "Button", testId: "ok",
                              frame: Rect(x: 0, y: 700, width: 100, height: 40)),
                ])
        }
    }

    private func run(_ wheel: FakeWheel, _ params: [String: Any]) async throws -> [String: Any] {
        try await AndroidWheel(
            fetch: { wheel.snapshot() }, swipe: { from, to, _ in wheel.swipe(from, to) }, settleMs: 0
        ).run(params)
    }

    private func failure(_ wheel: FakeWheel, _ params: [String: Any]) async -> String {
        do { _ = try await run(wheel, params); return "no error" } catch { return "\(error)" }
    }

    @Test func convergesForwardsAndBackwards() async throws {
        let wheel = FakeWheel(at: 9)
        let there = try await run(wheel, ["testId": "hour", "to": "17"])
        #expect(there["value"] as? String == "17" && there["index"] as? Int == 17 && there["from"] as? String == "09")
        #expect(there["swipes"] as? Int == 1 && there["pitchPx"] as? Int == 10)
        let back = try await run(wheel, ["testId": "hour", "to": "03"])
        #expect(back["value"] as? String == "03")
        // Up the column for a higher index, down it for a lower one; both start inside it.
        #expect(wheel.swipes[0].from.y > wheel.swipes[0].to.y && wheel.swipes[1].from.y < wheel.swipes[1].to.y)
        #expect(wheel.swipes.allSatisfy { (400...600).contains($0.from.y) && (200...800).contains($0.to.y) })
    }

    @Test func alreadyThereIsNoSwipe() async throws {
        let wheel = FakeWheel(at: 5)
        #expect(try await run(wheel, ["testId": "hour", "toIndex": "5"])["swipes"] as? Int == 0)
        #expect(wheel.swipes.isEmpty)
    }

    @Test func aWheelThatStopsShortSaysWhereItIs() async {
        let wheel = FakeWheel(at: 9)
        wheel.stuck = true
        let message = await failure(wheel, ["testId": "hour", "to": "17"])
        #expect(message.contains("did not move on the last 2 swipe(s)") && message.contains("\"09\" (index 9 of 0..23)"))
    }

    @Test func refusesByNameBeforeAnySwipe() async {
        let wheel = FakeWheel(at: 9)
        #expect(await failure(wheel, ["testId": "hour"]).contains("needs a target"))
        #expect(await failure(wheel, ["testId": "hour", "to": "99"]).contains("has no value \"99\". It offers: 00, 01"))
        #expect(await failure(wheel, ["testId": "hour", "toIndex": "24"]).contains("outside the range"))
        #expect(await failure(wheel, ["testId": "ok", "to": "x"]).contains("is not a wheel column"))
        #expect(await failure(wheel, ["testId": "nope", "to": "x"]).contains("nope"))
        wheel.labels = []
        #expect(await failure(wheel, ["testId": "hour", "to": "17"]).contains("publishes no item labels"))
        wheel.publishes = false
        #expect(await failure(wheel, ["testId": "hour", "to": "17"]).contains("publishes none"))
        #expect(wheel.swipes.isEmpty)
    }
}
