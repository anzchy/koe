import Foundation
import Testing
@testable import C1GRDBProbe

@Suite struct ProbeChildProtocolTests {
    @Test(arguments: ProbeChildStage.allCases)
    func matchingSuccessfulResponsePasses(stage: ProbeChildStage) throws {
        let data = Data("{\"schema\":1,\"status\":\"passed\",\"stage\":\"\(stage.rawValue)\"}".utf8)
        try ProbeChildProtocol.validate(stage: stage, exitedNormally: true, exitCode: 0, output: data)
    }
    @Test func nonzeroExitCannotPassWithSuccessfulJSON() {
        expectFailure(.childExitFailed, code: 9, output: "{\"schema\":1,\"status\":\"passed\",\"stage\":\"seed\"}")
    }
    @Test func signalCannotPassWithSuccessfulJSON() {
        expectFailure(.childSignalled, code: 9, normal: false, output: "{\"schema\":1,\"status\":\"passed\",\"stage\":\"seed\"}")
    }
    @Test func invalidJSONAndExtraOutputCannotPass() {
        expectFailure(.invalidJSON, output: "synthetic-sensitive-sentinel")
        expectFailure(.invalidJSON, output: "warning\n{\"schema\":1,\"status\":\"passed\",\"stage\":\"seed\"}")
        expectFailure(.invalidJSON, output: "{\"schema\":1,\"status\":\"passed\",\"stage\":\"seed\"}\n{}")
    }
    @Test func schemaStatusAndWrongStageCannotPass() {
        expectFailure(.invalidSchema, output: "{\"schema\":2,\"status\":\"passed\",\"stage\":\"seed\"}")
        expectFailure(.invalidStatus, output: "{\"schema\":1,\"status\":\"unknown\",\"stage\":\"seed\"}")
        expectFailure(.stageMismatch, output: "{\"schema\":1,\"status\":\"passed\",\"stage\":\"read\"}")
    }
    @Test func childReportedFailureCannotPassEvenWithZeroExitAndReasonIsWhitelisted() {
        expectFailure(.childReportedFailure, reason: .unsafeRoot, output: "{\"schema\":1,\"status\":\"failed\",\"reason\":\"unsafeRoot\"}")
        expectFailure(.childReportedFailure, code: 1, reason: .unknown, output: "{\"schema\":1,\"status\":\"failed\",\"reason\":\"synthetic-sensitive-sentinel\"}")
    }
    @Test func outputLimitIsEnforced() {
        expectFailure(.outputTooLarge, output: String(repeating: "x", count: 4096))
    }
    private func expectFailure(_ issue: ProbeChildIssue, code: Int32 = 0, normal: Bool = true,
                               reason: ProbeChildReason? = nil, output: String) {
        do {
            try ProbeChildProtocol.validate(stage: .seed, exitedNormally: normal, exitCode: code, output: Data(output.utf8))
            Issue.record("Invalid child result unexpectedly passed")
        } catch let failure as ProbeChildFailure {
            #expect(failure.stage == .seed)
            #expect(failure.issue == issue)
            #expect(failure.exitCode == code)
            #expect(failure.childReason == reason)
        } catch { Issue.record("Unexpected error category") }
    }
}
