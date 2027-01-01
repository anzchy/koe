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

    // Canonical handles remain private to Store-owned adapters.
    func runtimeOwner() async throws -> LibraryTaskRuntimeOwner { try await library.taskJournalRuntimeOwner() }
    func beginActivity(_ owner: LibraryTaskRuntimeOwner) async throws -> LibraryTaskActivity { try await library.beginTaskJournalActivity(owner: owner) }
    func beginCall(_ activity: LibraryTaskActivity, _ owner: LibraryTaskRuntimeOwner) async throws -> LibraryTaskRuntimeCall { try await library.beginTaskJournalRuntimeCall(activity, owner: owner) }
    func completeCall(_ call: LibraryTaskRuntimeCall, _ owner: LibraryTaskRuntimeOwner) async throws { try await library.completeTaskJournalRuntimeCall(call, owner: owner) }
    func retireActivity(_ activity: LibraryTaskActivity, _ owner: LibraryTaskRuntimeOwner) async throws { try await library.retireTaskJournalActivity(activity, owner: owner) }
    func reserve(_ owner: LibraryTaskRuntimeOwner) async throws -> LibraryTaskQuiescence { try await library.reserveTaskJournalQuiescence(owner: owner) }
    func cancelReservation(_ reservation: LibraryTaskQuiescence, _ owner: LibraryTaskRuntimeOwner) async throws { try await library.cancelTaskJournalQuiescence(reservation, owner: owner) }
    func coldReference(_ batch: BatchID, item: TaskJournalItemSeed, replacing: AttemptID, newRuntime: UUID) async throws -> TaskJournalColdReference {
        let id = library.root.libraryID
        return try await library.withValidatedDatabase { db in
            let reference = try db.taskJournalColdReference(batch, item: item, replacing: replacing, library: id)
            try db.taskJournalValidateCold(reference, item: item, newRuntime: newRuntime, library: id)
            return reference
        }
    }
    func promoteCold(_ reservation: LibraryTaskQuiescence, owner: LibraryTaskRuntimeOwner,
                     reference: TaskJournalColdReference, item: TaskJournalItemSeed,
                     binding: TaskJournalAttemptBinding, checkpoint: DownloadLifecycleCheckpoint,
                     observer: (@Sendable (TaskJournalColdCommit) throws -> Void)?) async throws -> LibraryTaskPromotion<TaskJournalAttemptBinding> {
        let id = library.root.libraryID
        return try await library.promoteTaskJournalQuiescence(reservation, owner: owner) { db in
            try db.taskJournalValidateCold(reference, item: item, newRuntime: binding.runtimeItemID, library: id)
            try db.taskJournalStart(binding, item: item, mode: .manualRetry, replacing: reference.attempt,
                                    library: id, cold: reference, connecting: checkpoint)
            try observer?(.init(item: item.id, previous: reference.attempt, attempt: binding.attemptID, connectingSequence: 2))
            return binding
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

    /// Stored batches, newest first. Read-only: it installs no schema, claims no
    /// runtime occupancy and settles nothing. A library without task history has none.
    public func batches(unfinishedOnly: Bool = false) async throws -> [TaskJournalBatchSummary] {
        let libraryID = library.root.libraryID
        let all = try await library.withValidatedDatabase { try $0.taskJournalBatches(library: libraryID) }
        return unfinishedOnly ? all.filter { $0.unfinishedCount > 0 } : all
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
                // Always ask B by attempt: a missing operation is not absence,
                // and a canonical C1/C2 registration outranks stale journal metadata.
                switch try await DownloadRegistrationHandoff(library: library).localReview(forAttempt: value.id) {
                case .unknown: break
                case .noBoundOperation(let id):
                    guard id == value.id else { throw StoreIssue.operationConflict }
                case .bound(let intent, let review):
                    guard intent.libraryID == libraryID, intent.batchID == batch, intent.attemptID == value.id,
                          value.operationID == nil || value.operationID == intent.operationID,
                          intent.source.verifiedSerial == history.items[item].source.verifiedSerial,
                          intent.source.originalName == history.items[item].source.originalName,
                          intent.source.byteCount == history.items[item].source.byteCount,
                          try ListResponse.normalizedRecordingTime(intent.source.recordedTime) == history.items[item].source.recordedTime else { throw StoreIssue.operationConflict }
                    history.items[item].attempts[attempt].registration = review.resolution
                case .registered(let record):
                    guard record.registration.attemptID == value.id, record.libraryID == libraryID,
                          value.operationID == nil || value.operationID == record.registration.operationID else { throw StoreIssue.operationConflict }
                    history.items[item].attempts[attempt].canonicalRecordingID = record.registration.recordingID
                    // Preserve actual recovered metadata where C2 has a handoff;
                    // no fabricated C2 receipt is made for a standalone C1 row.
                    history.items[item].attempts[attempt].registration = try await DownloadRegistrationHandoff(library: library).resolution(for: record.registration.operationID)
                }
            }
        }
        return history
    }
}
