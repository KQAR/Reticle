import Foundation
import Testing
import ReticleHostShared
@testable import ReticleHostCore

@Suite("Action batch")
struct ActionBatchTests {
    @Test func parsesBatchStepArray() async throws {
        let data = Data("""
        [
          { "gesture": "tap", "testId": "checkout.payButton" },
          { "gesture": "type", "text": "hello", "delayMs": 50 }
        ]
        """.utf8)

        let steps = try actionBatchSteps(from: data)

        #expect(steps.count == 2)
        #expect(steps[0]["gesture"] as? String == "tap")
        #expect(steps[0]["testId"] as? String == "checkout.payButton")
        #expect((steps[1]["delayMs"] as? NSNumber)?.intValue == 50)
    }

    @Test func rejectsNonArrayBatchFile() async {
        let data = Data(#"{ "gesture": "tap" }"#.utf8)

        #expect(throws: HelperError.self) {
            _ = try actionBatchSteps(from: data)
        }
    }

    @Test func aMisspelledKeyIsRefusedByName() async {
        #expect {
            _ = try ActRequest.fromBatchStep(["gesture": "tap", "testId": "pay", "verfy": "ref=r1"], defaultPackage: "a.b")
        } throws: { "\($0)".contains("\"verfy\"") }
        #expect(throws: HelperError.self) {
            _ = try ActRequest.fromBatchStep(["testId": "pay"], defaultPackage: "a.b")
        }
    }

    /// Every field an act puts on the wire is one a batch step may name.
    @Test func everyActFieldIsAcceptedInAStep() async throws {
        let step: [String: Any] = [
            "gesture": "wait", "package": "a.b", "testId": "t", "resourceId": "r", "css": "#c", "ref": "r1",
            "point": "1,2", "label": "l", "region": "x", "alias": "@1", "from": "1,2", "to": "3,4",
            "duration": "5", "text": "t", "container": "c", "direction": "up", "maxSwipes": "3", "toIndex": "1",
            "submit": true, "clear": true, "noToastProbe": true, "typeDelayMs": 1, "settle": true, "noSettle": true,
            "settleTimeoutMs": 1, "for": ["#a", "#b"], "gone": true, "idle": true, "textContains": "t",
            "timeoutMs": 1, "quietMs": 1, "verify": "ref=r1", "verifyTimeoutMs": 1, "traceOutput": "/tmp/t",
            "traceAuto": true, "traceDelayMs": 1, "serial": "s", "port": 1, "strict": true, "delayMs": 1,
        ]
        let wire = try ActRequest.fromBatchStep(step, defaultPackage: "a.b").wireParams
        #expect(Set(step.keys).subtracting(wire.keys) == ["strict", "delayMs"])
    }

    /// Stops at the failing step and hands over what ran before it.
    @Test func aFailureCarriesTheCompletedSteps() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("steps.json")
        try Data(#"[{"gesture":"tap","testId":"ok"},{"gesture":"tap","testId":"gone"},{"gesture":"tap","testId":"ok"}]"#.utf8)
            .write(to: file)
        let backend = FakeActBackend()
        let args = Args(["act", "batch", "--package", "a.b", "--file", file.path, "--trace-output", dir.path])
        do {
            try await cmdActBatch(backend, args)
            Issue.record("the second step should have failed")
        } catch let failure as BatchStepFailure {
            let object = try #require(try JSONSerialization.jsonObject(with: JsonEnvelope.encodeError(failure)) as? [String: Any])
            #expect(object["ok"] as? Bool == false)
            #expect((object["error"] as? String)?.contains("step 2 tap: no such node") == true)
            let data = try #require(object["data"] as? [String: Any])
            #expect(data["failedStep"] as? Int == 2)
            #expect((data["steps"] as? [[String: Any]])?.count == 1)
        }
        #expect(backend.acted == ["ok", "gone"])
    }
}

/// Answers `act` only; a tap on `gone` fails.
private final class FakeActBackend: HostBackend, @unchecked Sendable {
    var acted: [String] = []

    func act(_ request: ActRequest) async throws -> ActOutcome {
        let id = request.selector.testId ?? "?"
        acted.append(id)
        if id == "gone" { throw HelperError("no such node") }
        return ActOutcome(raw: ["gesture": request.gesture])
    }

    private func unused() -> Error { HelperError("not used by this test") }
    func ping() async throws -> PingResult { throw unused() }
    func listDevices() async throws -> [DeviceSummary] { throw unused() }
    func status(_ request: StatusRequest) async throws -> StatusResult { throw unused() }
    func launch(_ request: AppStartRequest) async throws -> RuntimeStartResult { throw unused() }
    func inject(_ request: AppStartRequest) async throws -> RuntimeStartResult { throw unused() }
    func uiReport(_ request: PackageRequest) async throws -> UiReportResult { throw unused() }
    func screenshot(_ request: ScreenshotRequest) async throws -> ScreenshotResult { throw unused() }
    func render(_ request: RenderRequest) async throws -> RenderResult { throw unused() }
    func mutate(_ request: MutateRequest) async throws -> MutationOutcome { throw unused() }
    func logs(_ request: PackageRequest) async throws -> [AppLogEntry] { throw unused() }
    func logcat() async throws -> [String] { throw unused() }
}
