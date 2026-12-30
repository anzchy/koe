import Foundation
import KoeDownload
import KoeProtocol

/// Explicit C4 persistence. These methods never verify a live device, grant a
/// retry, release a Queue blocker, publish a part or choose a C2 cancel outcome.
public struct TaskJournalStore: Sendable {
    private let library: KoeLibrary

    public init(library: KoeLibrary) { self.library = library }

    public func prepare() async throws {
        try await library.withValidatedDatabase { database in
            try database.ensureTaskJournalMigrations()
        }
    }

    /// Stable input order is persisted as position, independent of UUID order.
    public func createBatch(_ batch: BatchID, items: [TaskJournalItemSeed]) async throws {
        guard !items.isEmpty, items.count <= ReceiveLimits.maximumListCount,
              Set(items.map(\.id)).count == items.count,
              Set(items.map(\.source)).count == items.count else { throw StoreIssue.invalidRequest }
        let libraryID = library.root.libraryID
        try await library.withValidatedDatabase { database in
            try database.taskJournalCreateBatch(batch, items: items, library: libraryID)
        }
    }

    /// Records an explicitly requested attempt; not an authorization service.
    /// The coordinator must freshly verify selection and obtain user approval.
    /// An operation-bound predecessor needs the later strict C2 consumer, and
    /// cannot be replaced through this conservative core entry point.
    public func startAttempt(in batch: BatchID, item: TaskJournalItemSeed, attemptID: AttemptID,
                             runtimeItemID: UUID, processEpoch: UUID, mode: DownloadRegistrationMode,
                             replacing expected: AttemptID?) async throws -> TaskJournalAttemptBinding {
        let binding = TaskJournalAttemptBinding(batchID: batch, itemID: item.id, attemptID: attemptID,
            runtimeItemID: runtimeItemID, processEpoch: processEpoch, targetBytes: item.source.byteCount)
        let libraryID = library.root.libraryID
        try await library.withValidatedDatabase { database in
            try database.taskJournalStart(binding, item: item, mode: mode, replacing: expected, library: libraryID)
        }
        return binding
    }

    // Internal consumer: the only caller holds a Queue-created terminal
    // context. No public constructor/decoder turns history into this custody.
    func validateRetryPreparation(in batch: BatchID, item: TaskJournalItemSeed,
                                  previous: DownloadTerminalRetryContext) async throws {
        let libraryID = library.root.libraryID
        try await library.withValidatedDatabase { database in
            try database.taskJournalValidateRetry(batch, item: item, previous: previous, library: libraryID)
        }
    }

    func startReviewedAttempt(in batch: BatchID, item: TaskJournalItemSeed, attemptID: AttemptID,
                              runtimeItemID: UUID, processEpoch: UUID,
                              previous: DownloadTerminalRetryContext) async throws -> TaskJournalAttemptBinding {
        let libraryID = library.root.libraryID
        let binding = TaskJournalAttemptBinding(batchID: batch, itemID: item.id, attemptID: attemptID,
            runtimeItemID: runtimeItemID, processEpoch: processEpoch, targetBytes: item.source.byteCount)
        try await library.withValidatedDatabase { database in
            // Fresh producer snapshot and write share this synchronous library
            // actor turn: no await, cached review, receipt parsing or publication.
            try database.taskJournalValidateRetry(batch, item: item, previous: previous, library: libraryID)
            try database.taskJournalStart(binding, item: item, mode: .manualRetry,
                replacing: AttemptID(previous.attemptID), library: libraryID, reviewed: previous)
        }
        return binding
    }

    /// Sequence is the persistent sequence: attempt creation already wrote 1.
    /// A future Queue adapter must map its own sequence explicitly, not reuse 1.
    public func record(_ checkpoint: DownloadLifecycleCheckpoint, for binding: TaskJournalAttemptBinding) async throws {
        guard checkpoint.itemID == binding.runtimeItemID, checkpoint.attemptID == binding.attemptID.rawValue,
              checkpoint.processEpoch == binding.processEpoch, checkpoint.targetBytes == binding.targetBytes else {
            throw StoreIssue.operationConflict
        }
        var recording: RecordingID?
        if let operation = checkpoint.operationID {
            let fact = try await DownloadRegistrationHandoff(library: library).resolution(for: OperationID(operation))
            guard let fact, fact.operationID.rawValue == operation, fact.attemptID == binding.attemptID else {
                throw StoreIssue.operationConflict
            }
            if let acknowledgement = checkpoint.registration {
                let expected: ManagedRegistrationState
                switch fact.state {
                case .registered: expected = .registered
                case .savedPendingRegistration: expected = .savedPendingRegistration
                case .pendingReview: expected = .pendingReview
                default: expected = .unknown
                }
                guard acknowledgement.state == expected,
                      acknowledgement.recordingID == fact.registered?.registration.recordingID.rawValue,
                      acknowledgement.copyID == fact.registered?.registration.copy.id.rawValue else {
                    throw StoreIssue.operationConflict
                }
            }
            recording = fact.registered?.registration.recordingID
        }
        // The C2 read above can suspend. Current pointer, epoch, ordinal owner,
        // sequence and immutable operation are rechecked inside this transaction.
        let reference = recording, libraryID = library.root.libraryID
        try await library.withValidatedDatabase { database in
            try database.taskJournalRecord(checkpoint, binding: binding, recording: reference, library: libraryID)
        }
    }

    /// No activation or reconciliation on read. C2 facts are separate, current
    /// read-only observations, never persisted substitutes for C2 authority.
    public func history(for batch: BatchID) async throws -> TaskJournalBatchHistory? {
        let libraryID = library.root.libraryID
        guard var history = try await library.withValidatedDatabase({ database in
            try database.taskJournalHistory(batch, library: libraryID)
        }) else { return nil }
        for item in history.items.indices {
            for attempt in history.items[item].attempts.indices {
                let value = history.items[item].attempts[attempt]
                if let operation = value.operationID {
                    let fact = try await DownloadRegistrationHandoff(library: library).resolution(for: operation)
                    guard fact == nil || (fact?.operationID == operation && fact?.attemptID == value.id) else {
                        throw StoreIssue.operationConflict
                    }
                    history.items[item].attempts[attempt].registration = fact
                }
            }
        }
        return history
    }
}
