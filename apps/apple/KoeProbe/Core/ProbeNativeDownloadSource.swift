import Foundation
import KoeSession
import KoeDownload

// The probe's established names for the shared KoeKit types.
public typealias ProbeNativeDownloadAuthorization = CardDownloadAuthorization
public typealias ProbeNativeDownloadFailure = CardDownloadFailure

// The KoeKit source plus the command submission time that the probe reports.
public struct ProbeNativeDownloadSource: DownloadSource, ProbeCommandTimingProviding {
    private let source: any DownloadSource
    private let timing: ProbeAccessTiming?
    init(source: any DownloadSource, timing: ProbeAccessTiming?) { self.source = source; self.timing = timing }
    public func commandSubmissionTime(for attempt: UUID) async -> Duration? { await timing?.submissionTime(for: attempt) }
    public func verify(_ request: DownloadRequest) async throws -> DownloadVerification { try await source.verify(request) }
    public func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart { try await source.begin(request, attempt: attempt) }
    public func end(attempt: UUID) async { await source.end(attempt: attempt) }
}
