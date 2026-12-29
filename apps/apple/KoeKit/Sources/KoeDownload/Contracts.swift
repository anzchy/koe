import Foundation
import KoeProtocol
import KoeSession

public struct DownloadRequest: Equatable, Sendable {
    public let session: SessionContext
    public let entry: RecordingEntry
    public let candidate: CandidateMatch
    public let forceDownload: Bool
    public init(session: SessionContext, entry: RecordingEntry, candidate: CandidateMatch, forceDownload: Bool = false) {
        self.session = session; self.entry = entry; self.candidate = candidate; self.forceDownload = forceDownload
    }
}

public struct LocalCopy: Equatable, Sendable {
    public let location: URL
    public let byteCount: UInt64
    public let contentDigest: String
    public init(location: URL, byteCount: UInt64, contentDigest: String) {
        self.location = location; self.byteCount = byteCount; self.contentDigest = contentDigest
    }
}

public enum DownloadFailure: Error, Equatable, Sendable { case interrupted, invalidContent, storageFailure }
public enum DownloadOutcome: Equatable, Sendable { case saved(LocalCopy), failed(DownloadFailure), cancelled }
public enum RetentionStatus: Equatable, Sendable { case unknown, present, absent, anomalous }

public struct RetentionResult: Equatable, Sendable {
    public let status: RetentionStatus
    public let observations: [ListSnapshot]
    public init(status: RetentionStatus, observations: [ListSnapshot] = []) {
        self.status = status; self.observations = observations
    }
}

public struct DownloadReport: Equatable, Sendable {
    public let download: DownloadOutcome
    public let retention: RetentionResult
    public let registration: ManagedRegistrationAcknowledgement?
    public init(download: DownloadOutcome, retention: RetentionResult, registration: ManagedRegistrationAcknowledgement? = nil) {
        self.download = download; self.retention = retention; self.registration = registration
    }
}

public enum DownloadEvent: Equatable, Sendable {
    case effectiveBytes(received: UInt64, target: UInt64)
    case validating
    case finished(DownloadReport)
}

// 04 owns post-download content comparison and cleanup. No implementation of
// download scheduling, persistence, duplicate cleanup or retention inference in #11.
public enum CopyDisposition: Equatable, Sendable { case keepNew, keepBoth, keepVerifiedOriginal }
public protocol DownloadProviding: Sendable {
    func events(for request: DownloadRequest) async -> AsyncThrowingStream<DownloadEvent, Error>
    func cancel() async
}

// A verified inspection carries a freshly checked digest/length, not just a stale
// pre-download candidate flag. 04 can therefore keep the new copy if the old one
// disappeared, became damaged or changed after candidate matching.
public enum CopyInspection: Equatable, Sendable { case missing, damaged, verified(LocalCopy) }
public protocol CopyStorage: Sendable {
    func inspect(_ candidate: CandidateCopy) async throws -> CopyInspection
    func preserve(_ copy: LocalCopy, disposition: CopyDisposition) async throws
}

public protocol DownloadTimeSource: Sendable {
    func elapsed() async -> Duration
}
