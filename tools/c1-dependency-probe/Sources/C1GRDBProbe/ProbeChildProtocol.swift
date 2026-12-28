import Foundation

/// Host orchestration wire contract only. Contains no Process or database code.
public enum ProbeChildStage: String, CaseIterable, Sendable {
    case seed, read, backup, readBackup = "read-backup", migrate
}
public enum ProbeChildIssue: String, Sendable {
    case launchFailed, childSignalled, childExitFailed, outputTooLarge
    case invalidJSON, invalidSchema, invalidStatus, stageMismatch, childReportedFailure
}
public enum ProbeChildReason: String, Sendable {
    case unsafeRoot, rootNotEmpty, markerMissing, databaseMissing, unexpectedValue, migrationMismatch
    case grdbOperationFailed, unknown
}
public struct ProbeChildFailure: Error, Sendable {
    public let stage: ProbeChildStage
    public let issue: ProbeChildIssue
    public let exitCode: Int32?
    public let childReason: ProbeChildReason?
    public init(stage: ProbeChildStage, issue: ProbeChildIssue, exitCode: Int32? = nil, childReason: ProbeChildReason? = nil) {
        self.stage = stage; self.issue = issue; self.exitCode = exitCode; self.childReason = childReason
    }
}
public enum ProbeChildProtocol {
    private struct Response: Decodable {
        let schema: Int
        let status: String
        let stage: String?
        let reason: String?
    }
    /// Never propagates untrusted response text into the failure value.
    public static func validate(stage: ProbeChildStage, exitedNormally: Bool, exitCode: Int32, output: Data) throws {
        func failure(_ issue: ProbeChildIssue, reason: ProbeChildReason? = nil) -> ProbeChildFailure {
            .init(stage: stage, issue: issue, exitCode: exitCode, childReason: reason)
        }
        guard exitedNormally else { throw failure(.childSignalled) }
        guard output.count < 4096 else { throw failure(.outputTooLarge) }
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: output) }
        catch { throw failure(exitCode == 0 ? .invalidJSON : .childExitFailed) }
        guard response.schema == 1 else { throw failure(.invalidSchema) }
        if response.status == "failed" {
            throw failure(.childReportedFailure, reason: ProbeChildReason(rawValue: response.reason ?? "") ?? .unknown)
        }
        guard exitCode == 0 else { throw failure(.childExitFailed) }
        guard response.status == "passed" else { throw failure(.invalidStatus) }
        guard response.stage == stage.rawValue else { throw failure(.stageMismatch) }
    }
}
