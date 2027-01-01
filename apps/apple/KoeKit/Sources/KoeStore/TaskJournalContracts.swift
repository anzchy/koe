import Foundation
import KoeDownload
import KoeProtocol
import KoeSession

/// Source values only. No list index, session, clock origin or retry capability.
public struct TaskJournalSource: Hashable, Sendable {
    public let verifiedSerial: String
    public let originalName: String
    public let recordedTime: String
    public let byteCount: UInt64
}

/// Constructed from an already verified listing selection at the task boundary.
/// Keeping this value is not a fresh authorization or live re-verification.
public struct TaskJournalItemSeed: Sendable {
    public let id: ItemID
    public let source: TaskJournalSource
    public init(id: ItemID = ItemID(), selection: ListingSelection) throws {
        let snapshot = selection.userSnapshot
        guard selection.downloadRequired, snapshot.completeness == .complete,
              snapshot.session == selection.session, selection.source == selection.session.identity,
              let count = snapshot.independentCount, count > 0, count <= ReceiveLimits.maximumListCount,
              count == snapshot.entries.count,
              case .verifiedSerial(let serial) = selection.source, !serial.isEmpty,
              !selection.entry.originalName.isEmpty,
              selection.entry.byteCount > 0, selection.entry.byteCount <= ReceiveLimits.maximumFileBytes else {
            throw StoreIssue.invalidRequest
        }
        let time = try ListResponse.normalizedRecordingTime(selection.entry.recordedTime)
        let matches = try snapshot.entries.filter {
            let normalized = try ListResponse.normalizedRecordingTime($0.recordedTime)
            return $0.originalName == selection.entry.originalName && $0.byteCount == selection.entry.byteCount && normalized == time
        }
        guard matches.count == 1 else { throw StoreIssue.invalidRequest }
        self.id = id
        source = .init(verifiedSerial: serial, originalName: selection.entry.originalName,
                       recordedTime: time, byteCount: selection.entry.byteCount)
    }
}

/// Ephemeral explicit mapping. Stable ItemID is never inferred from Queue UUID.
/// Not Codable: reopen returns history, never a restored live owner/binding.
public struct TaskJournalAttemptBinding: Sendable {
    public let batchID: BatchID
    public let itemID: ItemID
    public let attemptID: AttemptID
    public let runtimeItemID: UUID
    public let processEpoch: UUID
    public let targetBytes: UInt64
}

public struct TaskJournalCheckpointHistory: Equatable, Sendable {
    public let sequence: UInt64
    public let phase: DownloadLifecyclePhase
    public let effectiveBytes: UInt64
    public let targetBytes: UInt64
    public let issue: DownloadIssue?
}

public enum TaskJournalReopenState: String, Sendable {
    case requiresRecheck, commitOutcomeUnknown, savedPendingRegistration, registered
}

public struct TaskJournalAttemptHistory: Sendable {
    public let id: AttemptID
    public let ordinal: UInt64
    public let processEpoch: UUID
    public let historicalMode: DownloadRegistrationMode
    public let operationID: OperationID?
    public let recordingID: RecordingID?
    public let checkpoints: [TaskJournalCheckpointHistory]
    // A separately queried, point-in-time C2 fact. Not a permit or an atomic
    // snapshot with the earlier journal read; C2 remains the sole authority.
    public internal(set) var registration: DownloadRegistrationResolution?
    // Actual C1/C2 registration found by canonical attempt lookup, including a
    // crash before the journal learned its operation. Never written as a permit.
    public internal(set) var canonicalRecordingID: RecordingID? = nil
    public var reopenState: TaskJournalReopenState {
        if canonicalRecordingID != nil { return .registered }
        switch registration?.state {
        case .registered: return .registered
        case .savedPendingRegistration: return .savedPendingRegistration
        default:
            return checkpoints.last?.phase == .commitUnknown || (operationID != nil && registration == nil)
                ? .commitOutcomeUnknown : .requiresRecheck
        }
    }
}

public struct TaskJournalItemHistory: Sendable {
    public let id: ItemID
    public let position: UInt64
    public let source: TaskJournalSource
    public let currentAttemptID: AttemptID?
    public internal(set) var attempts: [TaskJournalAttemptHistory]
}

public struct TaskJournalBatchHistory: Sendable {
    public let id: BatchID
    public let libraryID: LibraryID
    public internal(set) var items: [TaskJournalItemHistory]
}

/// Counts for one stored batch. Every item is registered, cancelled or unfinished.
/// Details and the possible next step come from `TaskJournalStore.history(for:)`.
public struct TaskJournalBatchSummary: Equatable, Identifiable, Sendable {
    public let id: BatchID
    public let itemCount: Int
    /// Items with an actual library registration, even if the journal missed it.
    public let registeredCount: Int
    /// Items whose current attempt confirmed a cancellation and left no saved file behind.
    public let cancelledCount: Int
    /// Waiting, running, interrupted, failed, or saved without a confirmed registration.
    public var unfinishedCount: Int { itemCount - registeredCount - cancelledCount }
    public init(id: BatchID, itemCount: Int, registeredCount: Int, cancelledCount: Int) {
        self.id = id; self.itemCount = itemCount
        self.registeredCount = registeredCount; self.cancelledCount = cancelledCount
    }
}
