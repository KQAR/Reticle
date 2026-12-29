import Foundation

func cmdDevices(_ backend: HostBackend, _ args: Args) async throws {
    let devices = try await backend.listDevices()
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success(["devices": devices.map(\.jsonObject)])
        return
    }
    if devices.isEmpty { print("devices: none"); return }
    for d in devices { print("  \(d.serial)  [\(d.state)]") }
}

func cmdDoctor(_ backend: HostBackend, _ args: Args) async throws {
    let ping = try await backend.ping()
    let devices = try await backend.listDevices()
    // Real devices only, so only under --target ios: the runner leaves its
    // recordings on a phone, and an Android doctor should not shell out to xcrun.
    let attachments = platformTarget(args) == "ios"
        ? await IosXCTestAttachments.scan(serial: serialOption(args)) : []
    // Online Android devices only (an offline/unauthorized one answers no shell).
    // A probe that fails costs its device a checkup, never the doctor run.
    var checkups: [String: AndroidDeviceCheckup] = [:]
    if let android = backend as? AndroidBackend {
        for d in devices where d.state == "device" {
            checkups[d.serial] = try? android.deviceCheckup(serial: d.serial)
        }
    }
    if JsonEnvelope.enabled(args) {
        var data: [String: Any] = [
            "helper": ["pong": true, "version": ping.version],
            "devices": devices.map { d -> [String: Any] in
                var o = d.jsonObject
                if let c = checkups[d.serial] { o["checkup"] = c.jsonObject }
                return o
            },
        ]
        if platformTarget(args) == "ios" {
            data["xctestAttachments"] = attachments.map { f -> [String: Any] in
                var o: [String: Any] = ["udid": f.udid, "name": f.name, "bytes": f.totalBytes,
                                        "warn": f.totalBytes > IosXCTestAttachments.warnBytes]
                if let error = f.error { o["error"] = error }
                return o
            }
        }
        try JsonEnvelope.success(data)
        return
    }
    print("helper: ok (cli version \(ping.version))")
    if devices.isEmpty { print("devices: none") }
    for d in devices {
        print("  \(d.serial)  [\(d.state)]")
        guard let c = checkups[d.serial] else { continue }
        print("    \(c.summary)")
        for f in c.findings {
            print("    \(f.kind == "unchecked" ? "?" : "!") \(f.id): \(f.evidence)")
            print("      fix: \(f.fix)")
        }
    }
    let advice = attachments.flatMap(IosXCTestAttachments.advice)
    if !advice.isEmpty {
        print("real devices:")
        advice.forEach { print($0) }
    }
}

func cmdStatus(_ backend: HostBackend, _ args: Args) async throws {
    let pkg = try args.require("package")
    let status = try await backend.status(StatusRequest(package: pkg))
    let advisory = RuntimeProcessStateStore().observe(
        package: pkg,
        serial: serialOption(args),
        result: status.jsonObject
    )
    if let advisory {
        publishRuntimeAdvisoryIfDaemonIsRunning(package: pkg, target: platformTarget(args), advisory: advisory)
    }
    if JsonEnvelope.enabled(args) {
        var data = status.jsonObject
        data["package"] = pkg
        if let advisory {
            data["advisory"] = advisory.jsonObject
        }
        try JsonEnvelope.success(data)
        return
    }
    print("package: \(pkg)")
    print("running: \(status.running)\(status.pid.map { " (pid=\($0))" } ?? "")")
    print("runtime: \(status.runtime ?? "unknown")")
    if let advisory {
        print("advisory: \(advisory.message)")
    }
}

func cmdInject(_ backend: HostBackend, _ args: Args) async throws {
    let pkg = try args.require("package")
    let isIos = (args.option("target") ?? "android") == "ios"
    var payload: String?
    // On iOS the injectable is a dylib (resolved by IosHelperClient); the Android
    // payload dex only applies to the Android/JDWP path.
    if isIos {
        payload = args.option("payload-dex")
    } else {
        let devPayload = "reticle-agent/android/build/reticle-payload/reticle-agent-payload.jar"
        payload = args.option("payload-dex")
            ?? (FileManager.default.fileExists(atPath: devPayload)
                ? FileManager.default.currentDirectoryPath + "/" + devPayload : nil)
    }
    // `--restart-under-debugger`: relax the input-dispatch ANR that can kill the app
    // while JDWP holds its main thread suspended. Opt-in, and the name says the
    // price: marking the debug app force-stops the target, so the app comes back on
    // its launch screen rather than the one you were driving.
    let started = try await backend.inject(AppStartRequest(
        package: pkg, payload: payload, restartUnderDebugger: args.flag("restart-under-debugger")
    ))
    RuntimeProcessStateStore().record(package: pkg, serial: serialOption(args), result: started.jsonObject)
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success(started.jsonObject)
        return
    }
    print("runtime live: \(started.packageName) pid=\(started.pid.map(String.init) ?? "?") port=\(started.port.map(String.init) ?? "?") agent=\(started.agentVersion ?? "?")")
    if !isIos {
        // The JDWP handshake dead-zone on a freshly launched debug process is
        // most of inject's 30s+ wall clock; a linked agent skips all of it.
        print("tip: debug builds that link the reticle-agent AAR auto-start on launch — no inject needed")
    }
}

func cmdUiReport(_ backend: HostBackend, _ args: Args) async throws {
    let pkg = try args.require("package")
    let outDir = args.option("output") ?? "reticle-report"
    let report = try await backend.uiReport(PackageRequest(package: pkg))
    let fm = FileManager.default
    try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let pruned = pruneStaleReportArtifacts(in: outDir, fm: fm)

    for key in ["snapshot", "semantics", "compact"] {
        guard let tree = report.trees[key] else { continue }
        let data = try JSONSerialization.data(withJSONObject: tree, options: [.prettyPrinted])
        try data.write(to: URL(fileURLWithPath: "\(outDir)/\(key).json"))
    }
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success([
            "output": outDir,
            "nodeCount": report.nodeCount as Any? ?? NSNull(),
            "compactItemCount": report.compactItemCount as Any? ?? NSNull(),
            "semanticNodeCount": report.semanticNodeCount as Any? ?? NSNull(),
            "prunedStaleArtifacts": pruned,
            "files": [
                "snapshot": "\(outDir)/snapshot.json",
                "semantics": "\(outDir)/semantics.json",
                "compact": "\(outDir)/compact.json",
            ],
        ])
        return
    }
    print("wrote report to \(outDir)")
    print("nodes: \(report.nodeCount.map(String.init) ?? "?"), compact items: \(report.compactItemCount.map(String.init) ?? "?"), semantic nodes: \(report.semanticNodeCount.map(String.init) ?? "?")")
    if pruned > 0 {
        print("pruned \(pruned) stale artifact(s) from a prior report (use `ui screenshot` for a fresh frame)")
    }
}

func pruneStaleReportArtifacts(in dir: String, fm: FileManager) -> Int {
    guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return 0 }
    var removed = 0
    for name in entries {
        let isLegacy = name == "screenshot.png"
            || name == "accessibility.json"
            || (name.hasPrefix("screen") && name.hasSuffix(".png")
                && Int(name.dropFirst("screen".count).dropLast(".png".count)) != nil)
        guard isLegacy else { continue }
        if (try? fm.removeItem(atPath: "\(dir)/\(name)")) != nil { removed += 1 }
    }
    return removed
}

func cmdLaunch(_ backend: HostBackend, _ args: Args) async throws {
    let pkg = try args.require("package")
    let started = try await backend.launch(AppStartRequest(package: pkg))
    RuntimeProcessStateStore().record(package: pkg, serial: serialOption(args), result: started.jsonObject)
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success(started.jsonObject)
        return
    }
    print("runtime live: \(started.packageName) pid=\(started.pid.map(String.init) ?? "?") port=\(started.port.map(String.init) ?? "?") agent=\(started.agentVersion ?? "?")")
}

@discardableResult
func cmdAct(_ backend: HostBackend, _ args: Args) async throws -> Int32 {
    guard let gesture = args.positional(1) else { throw HelperError("act needs a gesture (tap/swipe/drag/scroll-to/wheel/type/hide-keyboard/wait)") }
    if gesture == "batch" {
        try await cmdActBatch(backend, args)
        return 0
    }
    if gesture == "wait" {
        return try await cmdActWait(backend, args)
    }
    var request = ActRequest(
        gesture: gesture,
        package: try args.require("package"),
        selector: args.hostSelector(["test-id", "resource-id", "css", "ref", "point", "alias", "label", "region"])
    )
    request.from = args.option("from")
    request.to = args.option("to")
    request.duration = args.option("duration")
    request.text = args.option("text")
    request.container = args.option("container")
    request.direction = args.option("direction")
    request.maxSwipes = args.option("max-swipes")
    // `act wheel`: `--to` carries the VALUE the wheel should show; `--to-index` names
    // the position instead, for a wheel that publishes no labels.
    request.toIndex = args.option("to-index")
    // `type --submit`: press the keyboard's action key after typing (agent
    // editor action on Android, HID Return on the iOS simulator).
    request.submit = args.flag("submit")
    // `type --clear`: empty the field first, with a read-back that proves it.
    request.clear = args.flag("clear")
    // Every act watches the system Toast Queue: a text toast is in no window of
    // the app, so an action answered by one is otherwise indistinguishable from
    // one that hit nothing. `--no-toast-probe` opts out.
    request.noToastProbe = args.flag("no-toast-probe")
    // `type --type-delay <ms>`: pace the keystrokes for a field that loses them
    // out of the default single burst. `act type` reads the field back either
    // way and says what actually landed.
    request.typeDelayMs = try args.intOption("type-delay")
    // A selector tap re-resolves its point before dispatching by default, so a
    // rect made stale by an earlier relayout cannot send the touch to the
    // neighbouring control. `--settle` raises the budget for a target that is
    // genuinely animating in; `--no-settle` opts out of the confirm entirely.
    request.settle = args.flag("settle")
    request.noSettle = args.flag("no-settle")
    request.settleTimeoutMs = try args.intOption("settle-timeout")
    request.verify = args.option("verify")
    request.verifyTimeoutMs = try args.intOption("verify-timeout")
    if let out = args.option("trace-output") {
        request.traceOutput = out
    } else if let out = automaticSessionTraceOutput() {
        request.traceOutput = out
        request.traceAuto = true
    }
    request.traceDelayMs = try args.intOption("trace-delay")

    let outcome = try await backend.act(request)
    // Before the output branches: the panel's timeline does not depend on how the
    // caller wanted the result printed.
    if let trace = outcome.trace { publishTraceIfDaemonIsRunning(trace) }
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success(outcome.raw)
        return 0
    }
    print(outcome.displayFields.map { "\($0)=\($1)" }.sorted().joined(separator: " "))
    // A coordinate tap says why it had to be one. Printed as a warning either way:
    // an uncovered point is a coverage gap to file, and a COVERED one means the
    // agent measured pixels for something it could have named — losing the
    // re-resolution, settle confirm and stale-rect evidence a selector tap carries.
    if let warning = outcome.coverage?["warning"] as? String { print("warning: \(warning)") }
    // Printed for a selector tap too: the touch was aimed correctly and still may
    // not have landed, because the IME or a window above the target covers that
    // point. `settled=1` on its own reads as "the app got it".
    if let warning = outcome.obstruction?["warning"] as? String { print("warning: \(warning)") }
    // The tap aimed somewhere other than the frame's centre because only part of
    // the frame was reachable. Printed so the coordinate above can be reconciled
    // with the rect the caller reads in the tree.
    if let reach = outcome.reach { print("note: \(reach)") }
    // The strong, statable case of a wrong page-to-device fold: a DOM rect whose
    // centre is outside the web view that draws it. Measured on a real page whose
    // rects were ~130px off, where the tap reported `settled=1` and nothing happened
    // — only a screenshot showed the mismatch.
    if let suspect = outcome.rectSuspect { print("warning: \(suspect)") }
    // The tree did not vouch for what this selector resolved: a caption, a wrapper,
    // a plain row. A `note:` rather than a `warning:` — a framework-built field
    // really is driven this way (its handler is bound in JS and it publishes no role,
    // tabindex or aria), so the tap is legitimate; what the caller must not assume is
    // that a control was named.
    if let inert = outcome.targetInert { print("note: \(inert)") }
    // An in-process activation that was dispatched and answered `false` — which
    // UIKit also does for activations it PERFORMED. A warning rather than an error,
    // for exactly that reason: it used to throw, which reported `ok:false` about a
    // screen that had already navigated and skipped the verify/trace that would
    // have shown it.
    if let unconfirmed = outcome.activationWarning { print("warning: \(unconfirmed)") }
    if let verify = outcome.verify { printVerify(verify) }
    if let trace = outcome.trace {
        printTrace(trace, delta: !args.flag("no-delta"))
    }
    return 0
}

/// `act wait`: block until a stated predicate holds, then report a three-state
/// outcome with its evidence.
///
/// The outcome is a FIELD (`outcome`), and `--json` carries it under a normal
/// `{"ok": true, ...}` envelope even on a timeout — a predicate that did not come
/// true is an observation, not a tool failure. The exit code is an opt-in lossy
/// projection of that field for shell/CI callers (`--strict`), never the primary
/// channel: a non-zero exit reads as "the command broke" to an agent driving this
/// through a shell, which is worse than a clear line on stdout.
private func cmdActWait(_ backend: HostBackend, _ args: Args) async throws -> Int32 {
    var request = ActRequest(
        gesture: "wait",
        package: try args.require("package"),
        // `point` and `alias` are forwarded even though a wait cannot use them: the
        // backend refuses each BY NAME ("a coordinate always resolves", "an alias
        // describes the screen a wait exists to watch change"). Dropping them here
        // would silently downgrade those to the generic "needs a predicate".
        selector: args.hostSelector(["test-id", "resource-id", "css", "ref", "label", "alias", "point"])
    )
    // Repeatable: several `--for` are candidates, and the result names the one hit.
    request.waitFor = args.values("for")
    request.waitGone = args.flag("gone")
    request.waitIdle = args.flag("idle")
    // `--text` on a wait means "contains this substring", not `type`'s "send this
    // text". Renamed on the wire so a batch step can never be read as a type.
    request.textContains = args.option("text")
    request.timeoutMs = try args.intOption("timeout")
    request.quietMs = try args.intOption("quiet-for")

    let result = try await backend.act(request)
    let outcome = result.outcome ?? "unknown"
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success(result.raw)
    } else {
        printWait(result.raw, outcome: outcome)
    }
    guard let strict = args.option("strict"), strict != "false" else { return 0 }
    switch outcome {
    case "resolved": return 0
    case "absent": return 3
    // Distinct from 3 on purpose: an agent may act on `absent` ("this is not
    // there"), but must only switch tactics on `unknowable` ("I could not see").
    case "unknowable": return 4
    default: return 1
    }
}

private func printWait(_ r: [String: Any], outcome: String) {
    let predicate = (r["predicate"] as? String) ?? "?"
    let elapsed = intOf(r["elapsedMs"]) ?? 0
    let polls = intOf(r["polls"]) ?? 0
    let changes = intOf(r["treeChanges"]) ?? 0
    let verb = outcome == "resolved" ? "in" : "after"
    var head = "wait \(predicate): \(outcome.uppercased()) \(verb) \(elapsed)ms (\(polls) polls, \(changes) tree changes)"
    // Several `--for`: the candidate that decided it (the hit, or the one still there).
    if let which = r["which"] as? String { head += " which=\(which)" }
    if let source = r["source"] as? String { head += " source=\(source)" }
    if let ref = r["ref"] as? String { head += " ref=\(ref)" }
    print(head)
    if let text = r["observedText"] as? String { print("  observed: \"\(text)\"") }
    if let reasons = r["reasons"] as? [Any], !reasons.isEmpty {
        print("  reasons: \(reasons.map { "\($0)" }.joined(separator: ", "))")
    }
    if let caveats = r["caveats"] as? [Any], !caveats.isEmpty {
        print("  caveats: \(caveats.map { "\($0)" }.joined(separator: ", "))")
    }
    if let next = r["next"] as? [Any], !next.isEmpty {
        for step in next { print("  next: \(step)") }
    }
}

func intOf(_ value: Any?) -> Int? {
    switch value {
    case let int as Int: return int
    case let num as NSNumber: return num.intValue
    case let str as String: return Int(str)
    default: return nil
    }
}

func cmdActBatch(_ backend: HostBackend, _ args: Args) async throws {
    let pkg = try args.require("package")
    let file = try args.require("file")
    let data = try Data(contentsOf: URL(fileURLWithPath: file))
    let steps = try actionBatchSteps(from: data)
    guard !steps.isEmpty else {
        throw HelperError("act batch file must contain at least one step")
    }
    // Every step is read before the first one runs: a typo in step 5 must not be
    // found after steps 1-4 have already changed the app.
    let requests = try steps.enumerated().map { index, step in
        do {
            return try ActRequest.fromBatchStep(step, defaultPackage: pkg)
        } catch {
            throw HelperError("act batch step \(index + 1): \(error)")
        }
    }
    let traceRoot = args.option("trace-output")
    let autoTrace = traceRoot == nil ? automaticSessionTraceOutput() : nil
    var results: [[String: Any]] = []
    for (index, rawStep) in steps.enumerated() {
        var request = requests[index]
        let gesture = request.gesture
        if request.traceOutput == nil {
            if let traceRoot {
                request.traceOutput = URL(fileURLWithPath: traceRoot)
                    .appendingPathComponent(String(format: "step-%02d-%@", index + 1, gesture))
                    .path
            } else if let autoTrace {
                request.traceOutput = autoTrace
                request.traceAuto = true
            }
        }
        if let delay = try args.intOption("trace-delay"), request.traceDelayMs == nil {
            request.traceDelayMs = delay
        }
        let result: [String: Any]
        do {
            result = try await backend.act(request).raw
        } catch {
            throw BatchStepFailure("act batch step \(index + 1) \(gesture): \(error)", step: index + 1, results: results)
        }
        results.append(["index": index + 1, "gesture": gesture, "result": result])
        if let trace = result["trace"] as? [String: Any] { publishTraceIfDaemonIsRunning(trace) }
        if JsonEnvelope.enabled(args) == false {
            print("step \(index + 1) \(gesture): \(compactResultLine(result))")
            if let verify = result["verify"] as? [String: Any] { printVerify(verify) }
            if let trace = result["trace"] as? [String: Any] {
                printTrace(trace, delta: !args.flag("no-delta"))
            }
        }
        // A `wait` step is the only step that can report a non-fatal
        // disappointment: it never throws, because a predicate that did not come
        // true is an observation. But inside a BATCH the usual intent is a gate —
        // "do not run the next step until the screen is ready" — so a step may opt
        // into stopping the batch with `"strict": true`. Left off, the batch
        // continues and the outcome is just recorded in the step's result.
        if gesture == "wait", batchFlag(rawStep["strict"]) {
            let outcome = (result["outcome"] as? String) ?? "unknown"
            if outcome != "resolved" {
                let predicate = (result["predicate"] as? String) ?? "?"
                let why = (result["reasons"] as? [Any])?.map { "\($0)" }.joined(separator: ", ")
                throw BatchStepFailure(
                    "batch step \(index + 1) wait (\(predicate)) ended \(outcome.uppercased())"
                        + (why?.isEmpty == false ? " — \(why!)" : "")
                        + ". The step was marked strict, so the batch stops here.",
                    step: index + 1, results: results
                )
            }
        }
        if let delayMs = batchInt(rawStep["delayMs"]), delayMs > 0 {
            // `Task.sleep`, not `Thread.sleep`: inside an async command this is a
            // cancellation point, so a Ctrl-C between batch steps stops the run
            // instead of sitting out the delay first.
            try? await Task.sleep(for: .milliseconds(delayMs))
        }
    }
    if JsonEnvelope.enabled(args) {
        try JsonEnvelope.success(["count": results.count, "steps": results])
    }
}

/// A batch that stopped partway. The steps before the failure did run and did
/// change the app, so `--json` carries their results and the failing step's number
/// next to the error.
struct BatchStepFailure: Error, CustomStringConvertible, JsonErrorData {
    let description: String
    let jsonErrorData: [String: Any]

    init(_ message: String, step: Int, results: [[String: Any]]) {
        description = message
        jsonErrorData = ["failedStep": step, "count": results.count, "steps": results]
    }
}

func actionBatchSteps(from data: Data) throws -> [[String: Any]] {
    let value = try JSONSerialization.jsonObject(with: data)
    guard let array = value as? [[String: Any]] else {
        throw HelperError("act batch file must be a JSON array of step objects")
    }
    return array
}

private func compactResultLine(_ result: [String: Any]) -> String {
    result
        .filter { $0.key != "verify" && $0.key != "trace" }
        .map { "\($0)=\($1)" }
        .sorted()
        .joined(separator: " ")
}

/// Interpret a batch step's boolean (`true`, `"true"`, `1`).
private func batchFlag(_ value: Any?) -> Bool {
    switch value {
    case let b as Bool: return b
    case let s as String: return s == "true" || s == "1"
    case let n as NSNumber: return n.boolValue
    default: return false
    }
}

private func batchInt(_ value: Any?) -> Int? {
    switch value {
    case let int as Int:
        return int
    case let number as NSNumber:
        return number.intValue
    case let double as Double:
        return Int(double)
    default:
        return nil
    }
}

func printVerify(_ v: [String: Any]) {
    let sel = v["selector"] as? String ?? "?"
    let changed = (v["changed"] as? Bool) ?? false
    let changes = (v["changes"] as? [[String: Any]]) ?? []
    if let note = v["note"] as? String {
        print("verify \(sel): \(note)")
    } else if changed {
        print("verify \(sel): changed (\(changes.count) field\(changes.count == 1 ? "" : "s"))")
        for ch in changes {
            let field = ch["field"] as? String ?? "?"
            let before = ch["before"].map { "\($0)" } ?? "null"
            let after = ch["after"].map { "\($0)" } ?? "null"
            print("  \(field): \(before) -> \(after)")
        }
    } else {
        // Say WHAT was compared. `--verify` watches the one node the selector
        // names, so a tap that replaced the whole screen printed
        // "verify @x: no change" beside a trace recording 101 changes — which
        // reads as "the tap did nothing", the opposite of what happened.
        print("verify \(sel): this node's watched fields are unchanged "
            + "(--verify watches only \(sel); read `trace log` for what the action changed elsewhere)")
    }
}

func printTrace(_ v: [String: Any], delta: Bool = true) {
    let path = v["path"] as? String ?? "?"
    let changes = v["changeCount"] ?? "?"
    print("trace: wrote \(path) (\(changes) change(s))")
    guard delta, let lines = actDeltaLines(v) else { return }
    lines.forEach { print($0) }
}

/// The before→after delta every `act` prints under its trace line: the trace's own
/// ranked diff, rendered by `trace log`'s renderer so the two never word the same
/// evidence differently — including the empty diff, which is two findings and is
/// printed as such rather than as a bare "no change". Costs no capture: the
/// snapshots and the diff were already taken for the trace.
///
/// Deliberately no "settled" verdict about the screen (see `act wait` in the
/// roadmap's dropped list: a stillness signal cannot see a transform animation).
/// What it states instead is the fact that bounds it — when the after-state was
/// read — and where the whole after-screen is when the delta was cut.
func actDeltaLines(_ trace: [String: Any], maxChanges: Int = 8) -> [String]? {
    guard let path = trace["path"] as? String,
          let entry = TraceDigest.entry(at: URL(fileURLWithPath: path))
    else { return nil }
    var head = "delta: \(entry.realChanges.count) change(s)"
    if let ms = intOf(trace["afterDelayMs"]) {
        head += ms > 0
            ? ", after-state read \(ms)ms after the gesture (a slower transition is not in it yet)"
            : ", after-state read when --verify's poll returned"
    }
    var lines = [head]
    lines += TraceDigest.changeLines(entry, maxChanges: maxChanges).map { "  " + $0 }
    if entry.realChanges.count > maxChanges || entry.manifestTruncation != nil {
        let after = trace["afterSnapshot"] as? String ?? "after.snapshot.json"
        lines.append("  whole after-screen: reticle ui compact \(URL(fileURLWithPath: path).appendingPathComponent(after).path)")
    }
    return lines
}

private func publishTraceIfDaemonIsRunning(_ trace: [String: Any]) {
    guard
        let dir = trace["path"] as? String,
        let manifest = trace["manifest"] as? String
    else { return }
    let path = URL(fileURLWithPath: dir).appendingPathComponent(manifest).path
    if case .failure(let error) = DaemonEventPublisher().publishActionTrace(path: path) {
        FileHandle.standardError.write(Data("warning: could not publish trace to reticle serve: \(error)\n".utf8))
    }
}

/// The event-bus target prefix for the selected platform (`android:` / `ios:`).
func platformTarget(_ args: Args) -> String {
    (args.option("target") ?? "android")
}

private func publishRuntimeAdvisoryIfDaemonIsRunning(package: String, target: String, advisory: RuntimeProcessAdvisory) {
    let event = EventPostRequest(
        target: "\(target):\(package)",
        source: "runtime",
        type: "runtime.advisory",
        payload: advisory.jsonObject.mapValues(JSONValue.fromAny)
    )
    if case .failure(let error) = DaemonEventPublisher().publishEvent(event) {
        FileHandle.standardError.write(Data("warning: could not publish runtime advisory to reticle serve: \(error)\n".utf8))
    }
}

/// Where an action records when the caller did not pass `--trace-output`.
///
/// A live `reticle serve` session wins, so traces keep landing beside that
/// session's events and reaching its panel. With no daemon this falls back to an
/// auto session instead of recording nothing — the ad-hoc runs were the ones
/// leaving no evidence behind, and they are the ones most worth reconstructing.
///
/// Set `RETICLE_NO_AUTO_TRACE=1` to opt out and go back to recording only when
/// asked. Nothing here can fail an action: on any error the action still
/// dispatches, just unrecorded.
func automaticSessionTraceOutput(
    discovery: DaemonDiscovery = DaemonDiscovery(),
    autoSession: AutoSession = AutoSession(),
    environment: [String: String] = ProcessInfo.processInfo.environment
) -> String? {
    if let info = discovery.readLive() {
        return discovery.traceDirectory(for: info).path
    }
    if isTruthyEnvironmentFlag(environment["RETICLE_NO_AUTO_TRACE"]) { return nil }
    guard let dir = autoSession.currentTraceDirectory() else { return nil }
    // Prune after choosing, and never the session just chosen.
    let current = dir.deletingLastPathComponent().lastPathComponent
    let removed = autoSession.prune(excluding: current)
    if !removed.isEmpty {
        // Evidence disappearing quietly is its own small dishonesty.
        FileHandle.standardError.write(Data(
            "note: pruned \(removed.count) old auto-recorded session(s): \(removed.joined(separator: ", "))\n".utf8
        ))
    }
    return dir.path
}

private func isTruthyEnvironmentFlag(_ value: String?) -> Bool {
    guard let value = value?.lowercased() else { return false }
    return value == "1" || value == "true" || value == "yes"
}

private func serialOption(_ args: Args) -> String? {
    args.option("serial").flatMap { $0 == "true" ? nil : $0 }
}
