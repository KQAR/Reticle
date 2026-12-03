import Foundation
import Testing
import ReticleProtocol
@testable import ReticleHostAct

/// The iOS `act wait` poll loop, driven with an injected clock and snapshot source
/// so the timing behaviour is pinned without a simulator.
///
/// The classification itself is covered by the shared fixture table in
/// ReticleProtocol's suite; what is tested here is the loop around it — budget,
/// backoff, quiescence bookkeeping, early exit, and the argument refusals.
@Suite(.serialized)
struct WaitRunnerTests {

    /// A snapshot with one node, so a selector can resolve or miss on demand.
    private func snapshot(testId: String?, text: String? = nil, visible: Bool = true) -> Snapshot {
        var nodes: [String: Node] = [
            "r0": Node(
                ref: "r0",
                kind: .application,
                typeName: "UIApplication",
                role: "application",
                children: testId == nil ? [] : ["r1"]
            )
        ]
        if let testId {
            nodes["r1"] = Node(
                ref: "r1",
                parentRef: "r0",
                kind: .view,
                typeName: "UILabel",
                role: "text",
                text: text,
                testId: testId,
                frame: Rect(x: 0, y: 0, width: 100, height: 40),
                isVisible: visible,
                isInteractive: true
            )
        }
        return Snapshot(
            capturedAtMillis: 0,
            platform: "ios",
            screen: ScreenInfo(size: Size(width: 390, height: 844), density: 3),
            rootRef: "r0",
            nodes: nodes
        )
    }

    /// A runner whose clock advances only when the loop sleeps, so a "10s" budget
    /// costs no wall-clock time and the assertions are deterministic.
    private func runner(_ snapshots: [Snapshot]) -> WaitRunner {
        let clock = Clock()
        var index = 0
        var r = WaitRunner(fetch: {
            let s = snapshots[min(index, snapshots.count - 1)]
            index += 1
            return s
        })
        r.now = { clock.millis }
        r.sleep = { clock.millis += $0 }
        return r
    }

    private final class Clock {
        var millis = 0
    }

    @Test func resolvesOnTheFirstPollWhenAlreadyThere() async throws {
        let r = runner([snapshot(testId: "cart.total")])
        let out = await try r.run(
            predicate: WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "cart.total")),
            timeoutMs: 10_000,
            quietMs: 400
        )
        #expect(out["outcome"] as? String == "resolved")
        #expect(out["polls"] as? Int == 1)
        // Must not burn the budget once satisfied.
        #expect((out["elapsedMs"] as? Int ?? .max) == 0)
        #expect(out["predicate"] as? String == "appear testId=cart.total")
        #expect(out["ref"] as? String == "r1")
    }

    @Test func resolvesWhenTheNodeArrivesLater() async throws {
        // Missing for the first two polls, then present.
        let r = runner([
            snapshot(testId: nil),
            snapshot(testId: nil),
            snapshot(testId: "cart.total"),
        ])
        let out = await try r.run(
            predicate: WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "cart.total")),
            timeoutMs: 10_000,
            quietMs: 400
        )
        #expect(out["outcome"] as? String == "resolved")
        #expect(out["polls"] as? Int == 3)
        // Two 100ms backoff steps in the dense phase.
        #expect(out["elapsedMs"] as? Int == 200)
    }

    @Test func aMissOnASettledScreenIsAnHonestAbsent() async throws {
        let r = runner([snapshot(testId: nil)])
        let out = await try r.run(
            predicate: WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "cart.total")),
            timeoutMs: 1_000,
            quietMs: 400
        )
        #expect(out["outcome"] as? String == "absent")
        #expect(out["reasons"] == nil, "an honest negative carries no blocking reason")
        #expect((out["next"] as? [String])?.contains("ui compact --live to see what IS on screen") == true)
    }

    @Test func neverOverrunsTheBudget() async throws {
        let r = runner([snapshot(testId: nil)])
        let out = await try r.run(
            predicate: WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "nope")),
            timeoutMs: 1_050,
            quietMs: 400
        )
        // The last sleep is clamped to the remaining budget rather than a full
        // backoff step, so the reported elapsed time is never later than asked.
        let elapsed = out["elapsedMs"] as? Int ?? .max
        #expect(elapsed >= 1_050)
        #expect(elapsed <= 1_050, "elapsed \(elapsed) overran the 1050ms budget")
    }

    @Test func idleReturnsAsSoonAsTheScreenIsQuiet() async throws {
        let r = runner([snapshot(testId: "a")])
        let out = await try r.run(predicate: WaitPredicate(kind: .idle), timeoutMs: 30_000, quietMs: 400)
        #expect(out["outcome"] as? String == "resolved")
        #expect(out["predicate"] as? String == "idle")
        // Needs two polls to have a digest to compare, then the quiet window.
        #expect(out["polls"] as? Int == 5)
        #expect(out["elapsedMs"] as? Int == 400)
        #expect(out["treeChanges"] as? Int == 0)
    }

    @Test func idleOnANeverSettlingScreenIsUnknowable() async throws {
        // Every poll differs, so the digest never repeats.
        let r = runner((0..<400).map { snapshot(testId: "a", text: "tick \($0)") })
        let out = await try r.run(predicate: WaitPredicate(kind: .idle), timeoutMs: 2_000, quietMs: 400)
        #expect(out["outcome"] as? String == "unknowable")
        #expect((out["reasons"] as? [String]) == ["tree-still-changing"])
        #expect((out["treeChanges"] as? Int ?? 0) > 1)
    }

    @Test func textPredicateReportsWhatWasActuallyThere() async throws {
        let r = runner([snapshot(testId: "status", text: "Cart: 3 items")])
        let out = await try r.run(
            predicate: WaitPredicate(
                kind: .text,
                selector: ReticleProtocol.Selector(testId: "status"),
                textContains: "Paid"
            ),
            timeoutMs: 800,
            quietMs: 400
        )
        #expect(out["outcome"] as? String == "absent")
        #expect(out["observedText"] as? String == "Cart: 3 items")
    }

    @Test func aResolvableButInvisibleNodeStillCountsAsAppeared() async throws {
        // The case the dropped isVisible-based proposal got wrong.
        let r = runner([snapshot(testId: "status", text: "hi", visible: false)])
        let out = await try r.run(
            predicate: WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "status")),
            timeoutMs: 800,
            quietMs: 400
        )
        #expect(out["outcome"] as? String == "resolved")
        #expect((out["caveats"] as? [String]) == ["resolved-but-not-visible"])
    }

    @Test func severalCandidatesReturnOnTheBranchThatCameTrue() async throws {
        // Loading, loading, then the FAILURE branch. Waiting on the success branch
        // alone burns the whole budget and reports only that success is absent;
        // waiting on both returns as soon as one shows and names it.
        let screens = [snapshot(testId: nil), snapshot(testId: nil), snapshot(testId: "payment.failed")]
        let placed = WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "order.placed"))
        let failed = WaitPredicate(kind: .appear, selector: ReticleProtocol.Selector(testId: "payment.failed"))

        let one = await try runner(screens).run(predicate: placed, timeoutMs: 3_000, quietMs: 400)
        #expect(one["outcome"] as? String == "absent")
        #expect(one["elapsedMs"] as? Int == 3_000)

        let any = await try runner(screens).run(predicates: [placed, failed], timeoutMs: 3_000, quietMs: 400)
        #expect(any["outcome"] as? String == "resolved")
        #expect(any["elapsedMs"] as? Int == 200)
        #expect(any["which"] as? String == "testId=payment.failed")
        #expect(any["ref"] as? String == "r1")
        #expect(any["predicate"] as? String == "any of: appear testId=order.placed | appear testId=payment.failed")
    }

    @Test func allGoneNamesTheCandidateStillThere() async throws {
        let out = await try runner([snapshot(testId: "spinner")]).run(
            predicates: [
                WaitPredicate(kind: .gone, selector: ReticleProtocol.Selector(testId: "toast")),
                WaitPredicate(kind: .gone, selector: ReticleProtocol.Selector(testId: "spinner")),
            ],
            timeoutMs: 1_000,
            quietMs: 400
        )
        #expect(out["outcome"] as? String == "absent")
        #expect(out["which"] as? String == "testId=spinner")
        #expect(out["ref"] as? String == "r1")
    }

    @Test func severalForTokensBecomeCandidatesOfOneKind() async throws {
        let any = try WaitRunner.predicates(from: ["for": ["#a", "@b"]])
        #expect(WaitPredicate.describe(any) == "any of: appear testId=a | appear resourceId=b")
        let gone = try WaitRunner.predicates(from: ["for": ["#a", "css=#b"], "gone": true])
        #expect(WaitPredicate.describe(gone) == "all of: gone testId=a | gone css=#b")
        #expect(try WaitRunner.predicates(from: ["for": ["#a"]]).count == 1)
        #expect(try WaitRunner.predicates(from: ["for": "#a"]).count == 1)
        // A single candidate's refusals still apply to the list.
        #expect(throws: (any Error).self) { try WaitRunner.predicates(from: ["for": ["#a", "#b"], "point": "1,2"]) }
        #expect(throws: (any Error).self) {
            try WaitRunner.predicates(from: ["for": ["#a", "#b"], "textContains": "Paid"])
        }
        #expect(throws: (any Error).self) { try WaitRunner.predicates(from: ["for": ["#a", "idle"]]) }
        #expect(throws: (any Error).self) { try WaitRunner.predicates(from: ["for": ["idle", "#a"]]) }
    }

    @Test func predicateParsingMatchesTheVerifyTokenGrammar() async throws {
        #expect(try WaitRunner.predicate(from: ["for": "#cart.total"]).describe() == "appear testId=cart.total")
        #expect(try WaitRunner.predicate(from: ["for": "@status"]).describe() == "appear resourceId=status")
        #expect(try WaitRunner.predicate(from: ["for": "css=#pay"]).describe() == "appear css=#pay")
        #expect(try WaitRunner.predicate(from: ["for": "r7"]).describe() == "appear ref=r7")
        #expect(try WaitRunner.predicate(from: ["for": "testId=x"]).describe() == "appear testId=x")
        #expect(try WaitRunner.predicate(from: ["label": "Delete item"]).describe() == "appear label=Delete item")
        // `--region` narrows a label to one phrase, as it does for `act`.
        #expect(try WaitRunner.predicate(from: ["label": "Terms", "region": "Privacy"]).selector?.region == "Privacy")
        #expect(try WaitRunner.predicate(from: ["testId": "x", "gone": true]).describe() == "gone testId=x")
        #expect(
            try WaitRunner.predicate(from: ["testId": "x", "textContains": "Paid"]).describe()
                == "text testId=x contains \"Paid\""
        )
        #expect(try WaitRunner.predicate(from: ["idle": true]).describe() == "idle")
        #expect(try WaitRunner.predicate(from: ["for": "idle"]).describe() == "idle")
    }

    @Test func refusesPredicatesItCannotAnswer() async {
        // Each refusal exists because the alternative is a wait that always
        // "succeeds" and therefore means nothing.
        #expect(throws: (any Error).self) { try WaitRunner.predicate(from: [:]) }
        #expect(throws: (any Error).self) {
            try WaitRunner.predicate(from: ["testId": "x", "point": "10,20"])
        }
        #expect(throws: (any Error).self) {
            try WaitRunner.predicate(from: ["testId": "x", "alias": "@1"])
        }
        #expect(throws: (any Error).self) {
            try WaitRunner.predicate(from: ["testId": "x", "gone": true, "textContains": "y"])
        }
        #expect(throws: (any Error).self) {
            try WaitRunner.predicate(from: ["idle": true, "testId": "x"])
        }
        #expect(throws: (any Error).self) { try WaitRunner.parseWaitToken("bogus=1") }
    }
}
