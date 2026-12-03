import XCTest
@testable import ReticleProtocol

/// `act wait`'s outcome table, driven by the language-neutral fixture
/// reticle-protocol/fixtures/wait-classification.cases.json. The host runs this
/// one classifier for both Android and iOS, so this suite is its only pin.
final class WaitClassificationTests: XCTestCase {

    private struct Expect: Decodable {
        var outcome: WaitOutcome
        var reasons: [String] = []
        var caveats: [String] = []
        var which: Int?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            outcome = try c.decode(WaitOutcome.self, forKey: .outcome)
            reasons = try c.decodeIfPresent([String].self, forKey: .reasons) ?? []
            caveats = try c.decodeIfPresent([String].self, forKey: .caveats) ?? []
            which = try c.decodeIfPresent(Int.self, forKey: .which)
        }

        enum CodingKeys: String, CodingKey { case outcome, reasons, caveats, which }
    }

    private struct Case: Decodable {
        var name: String
        var predicate: WaitPredicate
        var probe: WaitProbe
        var quiet: Bool
        var expect: Expect
    }

    private struct Candidate: Decodable {
        var predicate: WaitPredicate
        var probe: WaitProbe
    }

    private struct MultiCase: Decodable {
        var name: String
        var candidates: [Candidate]
        var quiet: Bool
        var expect: Expect
    }

    private struct Cases: Decodable {
        var cases: [Case]
        var multiCases: [MultiCase]
    }

    private func loadFixture() throws -> Cases {
        // <repo>/reticle-swift/Tests/ReticleProtocolTests/<this file>
        let here = URL(fileURLWithPath: #filePath)
        let repoRoot = here.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = repoRoot
            .appendingPathComponent("reticle-protocol/fixtures/wait-classification.cases.json")
        let data = try Data(contentsOf: fixture)
        return try JSONDecoder().decode(Cases.self, from: data)
    }

    private func loadCases() throws -> [Case] { try loadFixture().cases }

    func testEveryMultiCandidateCaseCombinesAsSpecified() throws {
        let cases = try loadFixture().multiCases
        var failures: [String] = []
        for c in cases {
            let actual = WaitVerdict.classify(
                c.candidates.map(\.predicate), c.candidates.map(\.probe), quiet: c.quiet
            )
            if actual.outcome != c.expect.outcome || actual.reasons != c.expect.reasons
                || actual.caveats != c.expect.caveats || actual.which != c.expect.which {
                failures.append(
                    """
                      - \(c.name)
                          expected outcome=\(c.expect.outcome) reasons=\(c.expect.reasons) caveats=\(c.expect.caveats) which=\(String(describing: c.expect.which))
                          actual   outcome=\(actual.outcome) reasons=\(actual.reasons) caveats=\(actual.caveats) which=\(String(describing: actual.which))
                    """
                )
            }
        }
        XCTAssertTrue(failures.isEmpty, "multi-candidate wait disagreed with the fixture:\n" + failures.joined(separator: "\n"))
        // Guards the guard: both combinators must reach all three outcomes.
        for kind in [WaitPredicateKind.appear, .gone] {
            let outcomes = Set(cases.filter { $0.candidates.count > 1 && $0.candidates[0].predicate.kind == kind }
                .map(\.expect.outcome))
            XCTAssertEqual(outcomes, Set(WaitOutcome.allCases), "\(kind) multi-candidate cases must cover every outcome")
        }
    }

    func testMultiCandidateStopTestMatchesTheCombinator() {
        let a = WaitPredicate(kind: .appear, selector: Selector(testId: "a"))
        let b = WaitPredicate(kind: .appear, selector: Selector(testId: "b"))
        let hit = WaitProbe(resolved: true, digest: "x"), miss = WaitProbe(digest: "x")
        XCTAssertTrue(WaitVerdict.satisfied([a, b], [miss, hit]))
        XCTAssertFalse(WaitVerdict.satisfied([a, b], [miss, miss]))
        let ga = WaitPredicate(kind: .gone, selector: Selector(testId: "a"))
        let gb = WaitPredicate(kind: .gone, selector: Selector(testId: "b"))
        XCTAssertFalse(WaitVerdict.satisfied([ga, gb], [miss, hit]), "all-gone needs every candidate gone")
        XCTAssertTrue(WaitVerdict.satisfied([ga, gb], [miss, miss]))
        XCTAssertEqual(WaitPredicate.describe([a, b]), "any of: appear testId=a | appear testId=b")
        XCTAssertEqual(WaitPredicate.describe([ga, gb]), "all of: gone testId=a | gone testId=b")
        XCTAssertEqual(WaitPredicate.describe([a]), "appear testId=a")
    }

    func testEveryFixtureCaseClassifiesAsSpecified() throws {
        var failures: [String] = []
        for c in try loadCases() {
            let actual = WaitVerdict.classify(c.predicate, c.probe, quiet: c.quiet)
            if actual.outcome != c.expect.outcome
                || actual.reasons != c.expect.reasons
                || actual.caveats != c.expect.caveats {
                failures.append(
                    """
                      - \(c.name)
                          expected outcome=\(c.expect.outcome) reasons=\(c.expect.reasons) caveats=\(c.expect.caveats)
                          actual   outcome=\(actual.outcome) reasons=\(actual.reasons) caveats=\(actual.caveats)
                    """
                )
            }
        }
        XCTAssertTrue(
            failures.isEmpty,
            "wait classification disagreed with the fixture table:\n" + failures.joined(separator: "\n")
        )
    }

    func testFixtureCoversEveryOutcomeAndReason() throws {
        // Guards the guard: a table that stopped exercising a branch would pass the
        // test above while proving nothing.
        let cases = try loadCases()
        XCTAssertGreaterThanOrEqual(cases.count, 20, "expected a broad table, found \(cases.count)")
        let outcomes = Set(cases.map { $0.expect.outcome })
        XCTAssertEqual(outcomes, Set(WaitOutcome.allCases), "every outcome must appear in the table")
        let reasons = Set(cases.flatMap { $0.expect.reasons })
        for required in [
            WaitVerdict.reasonTreeStillChanging,
            WaitVerdict.reasonWindowUnfocused,
            WaitVerdict.reasonDomUnavailable,
            WaitVerdict.reasonDomUnsupportedKernel,
            WaitVerdict.reasonSelectorAmbiguous,
        ] {
            XCTAssertTrue(reasons.contains(required), "no fixture case exercises reason '\(required)'")
        }
        let caveats = Set(cases.flatMap { $0.expect.caveats })
        XCTAssertTrue(
            caveats.contains { $0.hasPrefix(WaitVerdict.caveatOccludedPrefix) },
            "no fixture case exercises an occlusion caveat"
        )
        XCTAssertTrue(caveats.contains(WaitVerdict.caveatMayBeUnbound))
        XCTAssertTrue(
            caveats.contains(WaitVerdict.caveatResolvedNotVisible),
            "no fixture case exercises the resolvable-but-invisible caveat — the exact case "
                + "the dropped isVisible-based proposal got wrong"
        )
    }

    func testTheSuccessTestIsResolutionNotVisibility() {
        // Pins the design correction that made this feature acceptable at all.
        let invisibleButTargetable = WaitProbe(
            resolved: true,
            source: "semantic:testId",
            visible: false,
            digest: "a"
        )
        let appear = WaitPredicate(kind: .appear, selector: Selector(testId: "checkout.status"))
        let appearVerdict = WaitVerdict.classify(appear, invisibleButTargetable, quiet: true)
        XCTAssertEqual(appearVerdict.outcome, .resolved, "an invisible but resolvable node HAS appeared")
        XCTAssertEqual(appearVerdict.caveats, [WaitVerdict.caveatResolvedNotVisible])

        let gone = WaitPredicate(kind: .gone, selector: Selector(testId: "checkout.status"))
        XCTAssertEqual(
            WaitVerdict.classify(gone, invisibleButTargetable, quiet: true).outcome,
            .absent,
            "an invisible but resolvable node is NOT gone"
        )
    }

    func testAnUnknowableIsNeverAnAbsent() {
        let predicate = WaitPredicate(kind: .appear, selector: Selector(testId: "x"))
        for probe in [
            WaitProbe(digest: "a", windowFocused: false),
            WaitProbe(digest: "a", scrollTravel: ["@l scroll:down"]),
            WaitProbe(digest: "a", ambiguous: true),
        ] {
            XCTAssertEqual(
                WaitVerdict.classify(predicate, probe, quiet: true).outcome,
                .unknowable,
                "this probe must not be reported as an honest negative"
            )
        }
        XCTAssertEqual(
            WaitVerdict.classify(predicate, WaitProbe(digest: "a"), quiet: true).outcome,
            .absent
        )
    }

    func testScheduleBacksOffAsTheBudgetBurns() {
        XCTAssertEqual(WaitSchedule.delayMs(elapsedMs: 0), 100)
        XCTAssertEqual(WaitSchedule.delayMs(elapsedMs: 1_999), 100)
        XCTAssertEqual(WaitSchedule.delayMs(elapsedMs: 2_000), 250)
        XCTAssertEqual(WaitSchedule.delayMs(elapsedMs: 4_999), 250)
        XCTAssertEqual(WaitSchedule.delayMs(elapsedMs: 5_000), 500)
        XCTAssertEqual(WaitSchedule.delayMs(elapsedMs: 60_000), 500)
    }

    func testPredicateDescribeEchoesWhatWasAsked() {
        XCTAssertEqual(
            WaitPredicate(kind: .appear, selector: Selector(testId: "cart.total")).describe(),
            "appear testId=cart.total"
        )
        XCTAssertEqual(
            WaitPredicate(kind: .gone, selector: Selector(cssSelector: "#toast")).describe(),
            "gone css=#toast"
        )
        XCTAssertEqual(
            WaitPredicate(
                kind: .text,
                selector: Selector(resourceId: "status"),
                textContains: "Paid"
            ).describe(),
            "text resourceId=status contains \"Paid\""
        )
        XCTAssertEqual(WaitPredicate(kind: .idle).describe(), "idle")
    }
}
