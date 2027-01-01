import Foundation
import KoeTransport

public protocol DownloadClock: DownloadTimeSource {
    func sleep(until deadline: Duration) async throws
}
public struct MonotonicDownloadClock: DownloadClock {
    private let start = ContinuousClock.now
    public init() {}
    public func elapsed() async -> Duration { start.duration(to: .now) }
    public func sleep(until deadline: Duration) async throws { try await ContinuousClock().sleep(until: start.advanced(by: deadline)) }
}
public enum DownloadVerification: Sendable { case unchanged, changed, unknown }
public enum DownloadInput: Sendable {
    case bytes(attempt: UUID, Data)
    case windowEnded(attempt: UUID)
}
public struct DownloadTransferStart: Sendable {
    public let outcome: SendOutcome
    public let input: AsyncThrowingStream<DownloadInput, Error>
    public init(outcome: SendOutcome, input: AsyncThrowingStream<DownloadInput, Error>) { self.outcome = outcome; self.input = input }
}
// Explicit selected requests only. Adapters bind every callback to its attempt and
// close the full response window after ALL data/errors. end() must finish closing
// even when its caller was cancelled, and return only after old traffic is isolated.
public protocol DownloadSource: Sendable {
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart
    func end(attempt: UUID) async
}
public enum DownloadQueueEvent: Sendable {
    case state(UUID, DownloadItemState)
    case bytesAccounted(UUID, UInt64) // raw core accounting; not the UI refresh channel
    case progress(DownloadBatchSnapshot, at: Duration) // throttled UI channel
    case report(UUID, DownloadReport)
    case issue(UUID, DownloadIssue)
}

// Experimental nil-default observation seam, NOT a durable policy/ack protocol.
// It exposes actual execution to deterministic synthetic probes. Callback return
// currently grants no retention or registration guarantee; the managed protocol
// is selected only after the paired sync/async experiment and behavioral RED.
public enum DownloadPublicationProbePhase: String, Equatable, Hashable, Sendable {
    case beforeRequest, prepared, beforeLink, linkedBeforeTemporaryUnlink
    case beforeReuseDiscard, afterReuseDiscard, afterTemporaryCleanupAttempt
    case beforeResult, afterResult, queueSettled, cancellationObserved
}
public struct DownloadPublicationProbeContext: Sendable {
    public let itemID: UUID
    public let attemptID: UUID
    public let request: DownloadRequest
    public let directory: URL
    public let prepared: DownloadPreparedPublication?
    public let report: DownloadReport?
    public let automaticContinuationPlanned: Bool?
    init(itemID: UUID, attemptID: UUID, request: DownloadRequest, directory: URL,
         prepared: DownloadPreparedPublication? = nil, report: DownloadReport? = nil, automaticContinuationPlanned: Bool? = nil) {
        self.itemID = itemID; self.attemptID = attemptID; self.request = request
        self.directory = directory; self.prepared = prepared; self.report = report
        self.automaticContinuationPlanned = automaticContinuationPlanned
    }
}
// Explicit fixture-only prototypes. Neither is the selected managed API.
public enum DownloadHandoffExperimentMode: String, Codable, Equatable, Sendable {
    case synchronousThreadBridge, asyncCriticalSection
}
public struct DownloadPublicationProbe: Sendable {
    public let experiment: DownloadHandoffExperimentMode?
    public let synchronous: (@Sendable (DownloadPublicationProbePhase, DownloadPublicationProbeContext) -> Void)?
    public let asynchronous: (@Sendable (DownloadPublicationProbePhase, DownloadPublicationProbeContext) async -> Void)?
    public init(synchronous: (@Sendable (DownloadPublicationProbePhase, DownloadPublicationProbeContext) -> Void)? = nil,
                asynchronous: (@Sendable (DownloadPublicationProbePhase, DownloadPublicationProbeContext) async -> Void)? = nil,
                experiment: DownloadHandoffExperimentMode? = nil) {
        self.synchronous = synchronous; self.asynchronous = asynchronous; self.experiment = experiment
    }
    func observe(_ phase: DownloadPublicationProbePhase, _ context: DownloadPublicationProbeContext) async {
        synchronous?(phase, context)
        await asynchronous?(phase, context)
    }
}

/// Current-process terminal custody only; not Codable, not a transport grant.
/// Only Queue can construct it after all publication/close/write owners retire.
public struct DownloadTerminalRetryContext: Sendable {
    public let runtimeItemID: UUID
    public let attemptID: UUID
    public let processEpoch: UUID
    public let journalSequence: UInt64
    public let operationID: UUID?
    public let c2Began: Bool
    public let preparedComplete: Bool
    public let physicalSaved: Bool
    public let receivedBytes: UInt64
    public let targetBytes: UInt64
    public let journalConfirmed: Bool
}

/// Only an irreversibly sealed Queue constructs this value. It contains no
/// capability, clock origin or caller-supplied quiescence boolean.
public struct DownloadQueueRetirement: Sendable {
    public let identity: UUID
    public let runtimeItems: [UUID]
    public let terminalAttempts: [DownloadTerminalRetryContext]
}
/// Transparent wrappers must forward this to the ACTUAL durable adapter.
/// Omitting the notification deliberately leaves its canonical activity pinned.
public protocol DownloadLifecycleRetirementReceiving: AnyObject, Sendable {
    func retireQueue(_ proof: DownloadQueueRetirement) async throws
}
