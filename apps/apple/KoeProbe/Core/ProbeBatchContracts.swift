// Integration: KoeProbeCore needs the local KoeDownload product in Package.swift.
// These reports contain private in-memory source/copy metadata: do not stringify
// snapshots or reports into OSLog. Use outcome.displayText and typed issue codes.
import Foundation
import KoeSession
import KoeDownload

public enum ProbeBatchIssue: Error, Equatable, Sendable {
    case busy, invalidSelection, incompleteSnapshot, identityChanged, catalogChanged, ambiguousOriginal
    case auditUnavailable, downloadFailed, cancelled, reselectRequired, savedCopyCannotBeRedownloaded, invalidTiming, awaitingUserResume
}
public enum ProbeBatchState: Equatable, Sendable { case idle, running, paused(ProbeBatchIssue), completed, partial, cancelled }
public enum ProbeBatchItemOutcome: String, Sendable {
    case downloadSucceeded, savedRetentionUnknown, savedOriginalAbsent, savedRetentionAnomalous, downloadFailed
    public var displayText: String {
        switch self {
        case .downloadSucceeded: "下载成功"
        case .savedRetentionUnknown: "下载成功，卡上状态待确认"
        case .savedOriginalAbsent: "下载成功，卡上已找不到原录音"
        case .savedRetentionAnomalous: "下载成功，卡上原件状态异常"
        case .downloadFailed: "下载失败，可重新下载"
        }
    }
}
public struct ProbeBatchItemReport: Sendable {
    public let id: UUID
    public let ordinal: Int
    public let report: DownloadReport
    public let observations: [ProbeAuditObservation]
    public let issue: ProbeBatchIssue?
    public var outcome: ProbeBatchItemOutcome {
        guard case .saved = report.download else { return .downloadFailed }
        switch report.retention.status {
        case .present: return .downloadSucceeded
        case .unknown: return .savedRetentionUnknown
        case .absent: return .savedOriginalAbsent
        case .anomalous: return .savedRetentionAnomalous
        }
    }
    public var requiresCardInspection: Bool { report.retention.status == .anomalous }
    public var advice: String? { requiresCardInspection ? "请重新检查录音卡" : nil }
}
// progress.completedCount is download-only; state.completed requires all A/B/C audits.
public struct ProbeBatchSnapshot: Sendable {
    public let state: ProbeBatchState
    public let progress: DownloadBatchSnapshot
    public let currentItemID: UUID?
    public let reports: [ProbeBatchItemReport]
    public let beganAt: Duration?
    public let endedAt: Duration?
    public var currentOrdinal: Int? {
        guard let currentItemID, let index = progress.items.firstIndex(where: { $0.id == currentItemID }) else { return nil }
        return index + 1
    }
    public var totalCount: Int { progress.items.count }
    // No representative native throughput / future audit-cost model yet.
    public var estimatedRemaining: Duration? { nil }
    // The projection never exports this snapshot's private requests/copy URLs.
    public func timingReport(intervals: [ProbeTimingInterval], transfers: [ProbeTransferTiming],
                             attemptItems: [UUID: UUID] = [:]) -> ProbeTimingReport {
        ProbeTimingReport(intervals: intervals, transfers: transfers, snapshot: self, attemptItems: attemptItems)
    }
    public var endToEndBytesPerSecond: Double? {
        guard let beganAt, let endedAt else { return nil }
        let saved = progress.items.filter { $0.state == .saved }.reduce(UInt64(0)) { $0 + $1.received }
        return ProbeTimingMath.rate(bytes: saved, began: beganAt, ended: endedAt)
    }
}
public enum ProbeBatchEvent: Sendable {
    case state(ProbeBatchState)
    case progress(ProbeBatchSnapshot)
    case itemState(UUID, DownloadItemState)
    case auditing(UUID, ProbeAuditPoint)
    case report(ProbeBatchItemReport)
}
