import Foundation
import ReticleHostShared
import ReticleProtocol

// `Selector` is spelled out in full throughout this file: the bare name is
// ambiguous against Foundation's ObjC selector type, and a file-private alias
// cannot appear in the signature of an internal, testable helper.

/// `act wait`: poll the live tree until a stated predicate holds, then report the
/// three-state answer (`resolved` / `absent` / `unknowable`).
///
/// Structured as a runner over an injected `fetch` closure so the loop is testable
/// without a device, and so the only platform-specific part is how a snapshot is
/// fetched. Resolution is the shared `SelectorResolution` — the one `act` uses —
/// and the classification and the screen-level probe come from `ReticleProtocol`,
/// pinned to one fixture table.
///
/// Needs no input surface: it only observes. So it works on real devices, like
/// `hide-keyboard` and unlike `tap`.
public struct WaitRunner {
    /// `async` because the snapshot comes over loopback HTTP (or a helper RPC),
    /// which is a real await — and because that makes every poll in `run` a
    /// cancellation point.
    public let fetch: SnapshotFetch
    /// Injectable clock, in milliseconds since an arbitrary origin.
    public var now: () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }
    /// Injectable so the tests can drive the schedule without real time; `async`
    /// so the real one is `Task.sleep`, which a cancelled command stops at.
    public var sleep: (Int) async -> Void = { ms in
        try? await Task.sleep(for: .milliseconds(ms))
    }

    public init(fetch: @escaping SnapshotFetch) {
        self.fetch = fetch
    }

    public func run(predicate: WaitPredicate, timeoutMs: Int, quietMs: Int) async throws -> [String: Any] {
        try await run(predicates: [predicate], timeoutMs: timeoutMs, quietMs: quietMs)
    }

    /// Several candidates (`--for` repeated): one capture per poll, every candidate
    /// resolved against it, stopped and classified by the ReticleProtocol
    /// combinator — any-of, or all-of for `gone`.
    public func run(predicates: [WaitPredicate], timeoutMs: Int, quietMs: Int) async throws -> [String: Any] {
        let started = now()
        let deadline = started + timeoutMs
        var polls = 0
        var treeChanges = 0
        var lastDigest: String?
        var lastChangeAt = started
        var probes = try await probeOnce(predicates)

        while true {
            polls += 1
            // Every probe of one poll shares the capture, so any one carries its digest.
            let digest = probes[0].digest
            if let previous = lastDigest, digest != previous {
                treeChanges += 1
                lastChangeAt = now()
            }
            lastDigest = digest

            let quiet = polls >= 2 && (now() - lastChangeAt) >= quietMs
            // An idle wait is DONE the moment the screen goes quiet — it must not
            // burn the rest of the budget once its whole predicate is satisfied.
            let satisfied = predicates[0].kind == .idle
                ? quiet : WaitVerdict.satisfied(predicates, probes)
            if satisfied || now() >= deadline {
                let verdict = WaitVerdict.classify(predicates, probes, quiet: quiet)
                return WaitRunner.render(
                    predicates: predicates,
                    verdict: verdict,
                    probes: probes,
                    elapsedMs: now() - started,
                    timeoutMs: timeoutMs,
                    polls: polls,
                    treeChanges: treeChanges,
                    sinceLastChangeMs: now() - lastChangeAt
                )
            }

            let delay = WaitSchedule.delayMs(elapsedMs: now() - started)
            // Never sleep past the deadline: a 500ms backoff with 80ms of budget
            // left would report a timeout later than the caller asked for.
            await sleep(min(delay, max(1, deadline - now())))
            // `sleep` swallows cancellation, so without this a cancelled wait would
            // keep polling back-to-back until its deadline.
            try Task.checkCancellation()
            probes = try await probeOnce(predicates)
        }
    }

    /// One poll: ONE capture, then each candidate resolved the way `act` resolves.
    private func probeOnce(_ predicates: [WaitPredicate]) async throws -> [WaitProbe] {
        let snapshot = try await fetch()
        // UNCAPPED: the digest decides quiescence, and a change past the render
        // cap (item #201 of a long list appearing) must still count as a change —
        // a capped digest reports "quiet" while the screen is visibly moving.
        let compact = CompactObservation.from(snapshot, maxItems: .max)
        // Screen-level half comes from ReticleProtocol.
        let base = WaitProbe.screenState(snapshot, compact)
        let semantic = SemanticTree.build(from: snapshot)
        return predicates.map { probe($0, snapshot, compact, semantic, base) }
    }

    private func probe(
        _ predicate: WaitPredicate, _ snapshot: Snapshot, _ compact: CompactObservation,
        _ semantic: SemanticTree, _ base: WaitProbe
    ) -> WaitProbe {
        guard let selector = predicate.selector else { return base }

        // The same resolution `act` performs — the shared `SelectorResolution`, not
        // a second lookup. The wait's whole contract is "a resolved wait guarantees
        // the next act resolves the same way", which only holds if both call one
        // resolver; this used to probe the view tree directly while `act` had its
        // own walk, so a wait could resolve where the tap that followed could not.
        //
        // Ambiguity (and a region that matches nothing) is CARRIED, not thrown: a
        // label that turns ambiguous mid-wait should end the wait with an
        // explanation, not an exception from inside a poll loop.
        let resolved: SelectorResolution.Resolved?
        do {
            resolved = try SelectorResolution.resolve(
                snapshot: snapshot, semantic: semantic, selector: selector
            )
        } catch is SelectorResolution.RegionMiss {
            // The node is there but the requested phrase is not (yet): an honest
            // negative, not an unknowable. Conflating it with the ambiguity below
            // would report "refusing to guess" for a phrase that simply has not
            // rendered.
            return base
        } catch {
            return withAmbiguous(base)
        }
        guard let resolved else { return base }

        let node = resolved.ref.flatMap { snapshot.nodes[$0] }
        let item = resolved.ref.flatMap { ref in compact.items.first { $0.ref == ref } }
        var probe = base
        probe.resolved = true
        probe.source = resolved.source
        probe.ref = resolved.ref
        // A node absent from the compact view is one the compact filter dropped (it
        // keeps visible nodes only), so treat missing-from-compact as not visible
        // rather than defaulting to true.
        probe.visible = node?.isVisible ?? (item != nil)
        probe.observedText = node?.text ?? node?.contentDescription
        probe.occludedBy = item?.occludedBy
        return probe
    }

    private func withAmbiguous(_ base: WaitProbe) -> WaitProbe {
        var probe = base
        probe.ambiguous = true
        return probe
    }

    /// Assemble the wire result. Kept static and internal so a test can assert the
    /// exact key set the CLI printer and `--json` consumers read.
    /// The node-level fields (`source`, `ref`, `observedText`) come from the
    /// candidate that decided the outcome; with several candidates and none
    /// deciding, there is no one node to report.
    public static func render(
        predicates: [WaitPredicate],
        verdict: WaitVerdict,
        probes: [WaitProbe],
        elapsedMs: Int,
        timeoutMs: Int,
        polls: Int,
        treeChanges: Int,
        sinceLastChangeMs: Int
    ) -> [String: Any] {
        var out: [String: Any] = [
            "gesture": "wait",
            "predicate": WaitPredicate.describe(predicates),
            "outcome": verdict.outcome.rawValue,
            "elapsedMs": elapsedMs,
            "timeoutMs": timeoutMs,
            "polls": polls,
            "treeChanges": treeChanges,
            "sinceLastChangeMs": sinceLastChangeMs,
        ]
        if !verdict.reasons.isEmpty { out["reasons"] = verdict.reasons }
        if !verdict.caveats.isEmpty { out["caveats"] = verdict.caveats }
        if let which = verdict.which, let selector = predicates[which].selector {
            out["which"] = selector.describe()
        }
        if let probe = probes.count == 1 ? probes[0] : verdict.which.map({ probes[$0] }) {
            if let source = probe.source { out["source"] = source }
            if let ref = probe.ref { out["ref"] = ref }
            if let text = probe.observedText { out["observedText"] = text }
        }
        let next = nextSteps(predicates: predicates, verdict: verdict)
        if !next.isEmpty { out["next"] = next }
        return out
    }

    /// Concrete follow-ups, so an `unknowable` hands back a tactic instead of just a
    /// complaint.
    public static func nextSteps(predicates: [WaitPredicate], verdict: WaitVerdict) -> [String] {
        var out: [String] = []
        func add(_ step: String) { if !out.contains(step) { out.append(step) } }
        func flag(_ s: ReticleProtocol.Selector) -> String? {
            if let v = s.testId { return "--test-id \(v)" }
            if let v = s.resourceId { return "--resource-id \(v)" }
            if let v = s.cssSelector { return "--css '\(v)'" }
            if let v = s.ref { return "--ref \(v)" }
            if let v = s.label { return "--label '\(v)'" }
            return nil
        }
        let marks = verdict.reasons + verdict.caveats
        // Order matters: the most specific blocker first. A caller (usually an agent)
        // acts on the first line, so a generic "try scrolling" must never outrank
        // "the DOM is unreadable right now".
        if marks.contains(where: { $0 == CompactObservation.occluderKeyboard || $0.hasSuffix(":keyboard") }) {
            add("act hide-keyboard")
        }
        if marks.contains(WaitVerdict.reasonWindowUnfocused) {
            // No command can dismiss another process's window from in here.
            add("resolve the foreground system window first (it is in no node of this tree)")
        }
        if marks.contains(WaitVerdict.reasonDomUnavailable) {
            add("dismiss the blocking JS modal, then re-run this wait")
        }
        if marks.contains(WaitVerdict.reasonDomUnsupportedKernel) {
            add("target it as a plain view (--test-id / --point); --css can never match this kernel")
        }
        if marks.contains(WaitVerdict.reasonSelectorAmbiguous) {
            add("narrow the selector (--test-id / --resource-id / --ref)")
        }
        // Scrolling can only ever produce a NATIVE node; a DOM element is not
        // brought into being by dragging a native container.
        if marks.contains(where: { $0.contains("scroll:") }) {
            for selector in predicates.compactMap(\.selector) where selector.cssSelector == nil {
                if let flag = flag(selector) { add("act scroll-to \(flag)") }
            }
        }
        if marks.contains(WaitVerdict.reasonTreeStillChanging) {
            add("raise --timeout, or wait for the screen to settle first (act wait --idle)")
        }
        if verdict.outcome == .absent {
            add("ui compact --live to see what IS on screen")
        }
        return out
    }

    /// The candidates the caller stated. `for` is one token or, from a repeated
    /// `--for` (or a batch step's array), several: the first goes through every
    /// refusal of `predicate(from:)` and fixes the kind, the rest share it.
    public static func predicates(from params: [String: Any]) throws -> [WaitPredicate] {
        var single = params
        guard let tokens = params["for"] as? [String] else { return [try predicate(from: params)] }
        single["for"] = tokens.first
        let first = try predicate(from: single)
        guard tokens.count > 1 else { return [first] }
        guard first.kind == .appear || first.kind == .gone, !tokens.contains("idle") else {
            throw HelperError(
                "several --for candidates wait for ANY of them to appear (or, with --gone, ALL to go); "
                    + "--text and --idle take a single --for"
            )
        }
        return [first] + (try tokens.dropFirst().map {
            WaitPredicate(kind: first.kind, selector: try parseWaitToken($0))
        })
    }

    /// Build the predicate the caller stated, with every refusal — the one
    /// implementation both platforms run.
    public static func predicate(from params: [String: Any]) throws -> WaitPredicate {
        let token = params["for"] as? String
        var selector: ReticleProtocol.Selector?
        if let token, token != "idle" {
            selector = try parseWaitToken(token)
        } else {
            let s = selectorFromWaitParams(params)
            if s.testId != nil || s.resourceId != nil || s.cssSelector != nil
                || s.ref != nil || s.label != nil {
                selector = s
            }
        }
        let gone = ActParams.isTruthy(params["gone"])
        let textContains = params["textContains"] as? String
        let idleRequested = ActParams.isTruthy(params["idle"]) || token == "idle"

        if idleRequested {
            if selector != nil {
                throw HelperError(
                    "wait --idle waits for the SCREEN to stop changing, so it takes no selector. "
                        + "Drop the selector, or drop --idle to wait for that selector instead."
                )
            }
            if gone || textContains != nil {
                throw HelperError("wait --idle takes neither --gone nor --text")
            }
            return WaitPredicate(kind: .idle)
        }
        // These two are checked BEFORE the missing-predicate error, so a caller who
        // passed something unusable gets told why it is unusable rather than the
        // generic "needs a predicate".
        if params["point"] != nil {
            throw HelperError(
                "wait cannot take --point: a raw coordinate always 'resolves', so there is nothing to wait for"
            )
        }
        if params["alias"] != nil {
            throw HelperError(
                "wait cannot take --alias: an outline alias describes the screen it was captured on, "
                    + "which is the screen a wait expects to change. Use --test-id / --resource-id / --css / --ref."
            )
        }
        guard let selector else {
            throw HelperError(
                "wait needs a predicate: --for '#testId' (or --test-id / --resource-id / --css / --ref / --label), "
                    + "optionally with --gone or --text <substring>; or --idle to wait for the screen to settle"
            )
        }
        if gone && textContains != nil {
            throw HelperError("wait takes --gone or --text, not both")
        }
        if gone { return WaitPredicate(kind: .gone, selector: selector) }
        if let textContains { return WaitPredicate(kind: .text, selector: selector, textContains: textContains) }
        return WaitPredicate(kind: .appear, selector: selector)
    }

    /// `--for`'s token grammar, identical to `--verify`'s so there is only one
    /// spelling to learn.
    public static func parseWaitToken(_ token: String) throws -> ReticleProtocol.Selector {
        if token.hasPrefix("#") { return ReticleProtocol.Selector(testId: String(token.dropFirst())) }
        if token.hasPrefix("@") { return ReticleProtocol.Selector(resourceId: String(token.dropFirst())) }
        if token.hasPrefix("css=") { return ReticleProtocol.Selector(cssSelector: String(token.dropFirst(4))) }
        if token.hasPrefix("testId=") { return ReticleProtocol.Selector(testId: String(token.dropFirst(7))) }
        if token.hasPrefix("resourceId=") { return ReticleProtocol.Selector(resourceId: String(token.dropFirst(11))) }
        if token.hasPrefix("ref=") { return ReticleProtocol.Selector(ref: String(token.dropFirst(4))) }
        if token.hasPrefix("label=") { return ReticleProtocol.Selector(label: String(token.dropFirst(6))) }
        if token.contains("=") {
            throw HelperError(
                "unrecognized --for selector '\(token)': use #<testId>, testId=<id>, @<resourceId>, "
                    + "resourceId=<id>, css=<selector>, label=<text>, ref=<ref>, or a bare ref"
            )
        }
        return ReticleProtocol.Selector(ref: token)
    }

    private static func selectorFromWaitParams(_ params: [String: Any]) -> ReticleProtocol.Selector {
        ReticleProtocol.Selector(
            testId: params["testId"] as? String,
            resourceId: params["resourceId"] as? String,
            cssSelector: (params["css"] as? String) ?? (params["cssSelector"] as? String),
            ref: params["ref"] as? String,
            label: params["label"] as? String,
            region: params["region"] as? String
        )
    }
}
