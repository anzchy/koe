import Foundation
import KoeDownload
import KoeProtocol
import KoeSession

public enum TaskJournalWriteBoundary: Equatable, Sendable {
    case waitingCommitted, checkpointCommitted
}
/// Actual adapter transaction boundary, never an authorization or a simulated
/// Queue phase. Observer return occurs before the adapter continues its work.
public struct TaskJournalWriteObservation: Sendable {
    public let boundary: TaskJournalWriteBoundary
    public let stableItemID: ItemID
    // Pending Queue input. At waitingCommitted its connecting row has NOT
    // committed yet; persistedSequence 1 identifies the actual waiting row.
    public let checkpoint: DownloadLifecycleCheckpoint
    public let persistedSequence: UInt64
}

/// Explicit approval mapping from an actual Queue snapshot and a verified list
/// selection. Neither this value nor historicalMode is a transport permission.
public struct TaskJournalQueueApproval: Sendable {
    public let item: TaskJournalItemSeed
    public let runtimeItemID: UUID
    public let historicalMode: DownloadRegistrationMode

    public init(queued: DownloadItemRecord, selection: ListingSelection,
                stableItemID: ItemID = ItemID(), mode: DownloadRegistrationMode = .ordinary) throws {
        let request = DownloadRequest(session: selection.session, entry: selection.entry,
                                      candidate: selection.candidate, forceDownload: selection.forceDownload)
        guard queued.state == .waiting, queued.received == 0, queued.request == request,
              mode == .manualRetry || mode == (selection.forceDownload ? .forcedDownload : .ordinary) else {
            throw StoreIssue.invalidRequest
        }
        item = try TaskJournalItemSeed(id: stableItemID, selection: selection)
        runtimeItemID = queued.id; historicalMode = mode
    }
}

/// A real durable initial/follow-up journal consumer. Queue owns observation
/// cadence and live control; Store alone owns SQL. No automatic retry/rebinding.
public actor TaskJournalDownloadJournal: DownloadLifecycleJournal {
    private struct Entry: Sendable {
        let binding: TaskJournalAttemptBinding
        var last: DownloadLifecycleCheckpoint?
    }
    private let store: TaskJournalStore
    private let writeObserver: (@Sendable (TaskJournalWriteObservation) async throws -> Void)?
    public let batchID: BatchID
    private var approvals: [UUID: TaskJournalQueueApproval]?
    private var preparing = false
    private var entries: [UUID: Entry] = [:]
    private var busy: Set<UUID> = []
    private var retryContexts: [UUID: DownloadTerminalRetryContext] = [:]

    public init(store: TaskJournalStore, batchID: BatchID = BatchID(),
                writeObserver: (@Sendable (TaskJournalWriteObservation) async throws -> Void)? = nil) {
        self.store = store; self.batchID = batchID; self.writeObserver = writeObserver
    }

    /// Explicit task-boundary action. Ordinary open/history never calls this.
    public func approve(_ items: [TaskJournalQueueApproval]) async throws {
        guard approvals == nil, !preparing, !items.isEmpty, items.count <= ReceiveLimits.maximumListCount,
              Set(items.map(\.runtimeItemID)).count == items.count,
              Set(items.map { $0.item.id }).count == items.count else { throw StoreIssue.invalidRequest }
        preparing = true
        defer { preparing = false }
        try await store.prepare()
        try await store.createBatch(batchID, items: items.map(\.item))
        approvals = Dictionary(uniqueKeysWithValues: items.map { ($0.runtimeItemID, $0) })
    }

    /// This call is the explicit new authorization. It never starts transport;
    /// the fresh Queue must still run its existing P1/C2 live verification.
    public func authorizeRetry(from previousQueue: DownloadQueue, item previousItem: UUID,
                               approval: TaskJournalQueueApproval) async throws {
        guard approvals == nil, !preparing, approval.historicalMode == .manualRetry else { throw StoreIssue.invalidRequest }
        preparing = true
        defer { preparing = false }
        let store = self.store, batch = batchID
        let context = try await previousQueue.withTerminalRetryGuard(previousItem) { terminal in
            guard terminal.runtimeItemID != approval.runtimeItemID else { throw StoreIssue.operationConflict }
            try await store.validateRetryPreparation(in: batch, item: approval.item, previous: terminal)
            return terminal
        }
        retryContexts[approval.runtimeItemID] = context
        approvals = [approval.runtimeItemID: approval]
    }

    public func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        guard let approved = approvals?[checkpoint.itemID], !busy.contains(checkpoint.itemID),
              checkpoint.targetBytes == approved.item.source.byteCount,
              checkpoint.sequence < UInt64(Int64.max) else { throw StoreIssue.operationConflict }
        busy.insert(checkpoint.itemID)
        defer { busy.remove(checkpoint.itemID) }
        var entry: Entry
        if let current = entries[checkpoint.itemID] {
            guard current.binding.attemptID.rawValue == checkpoint.attemptID,
                  current.binding.processEpoch == checkpoint.processEpoch else { throw StoreIssue.operationConflict }
            entry = current
        } else {
            guard checkpoint.sequence == 1, checkpoint.phase == .connecting, checkpoint.effectiveBytes == 0,
                  checkpoint.operationID == nil, checkpoint.registration == nil, checkpoint.issue == nil else {
                throw StoreIssue.operationConflict
            }
            let binding: TaskJournalAttemptBinding
            if let previous = retryContexts[checkpoint.itemID] {
                binding = try await store.startReviewedAttempt(in: batchID, item: approved.item,
                    attemptID: AttemptID(checkpoint.attemptID), runtimeItemID: checkpoint.itemID,
                    processEpoch: checkpoint.processEpoch, previous: previous)
                retryContexts.removeValue(forKey: checkpoint.itemID)
            } else {
                binding = try await store.startAttempt(in: batchID, item: approved.item,
                    attemptID: AttemptID(checkpoint.attemptID), runtimeItemID: checkpoint.itemID,
                    processEpoch: checkpoint.processEpoch, mode: approved.historicalMode, replacing: nil)
            }
            entry = Entry(binding: binding, last: nil)
            // Retain a committed attempt even when the following SQL write fails.
            // Never blindly mint another attempt or retry an uncertain commit.
            entries[checkpoint.itemID] = entry
            if let writeObserver {
                try await writeObserver(.init(boundary: .waitingCommitted, stableItemID: approved.item.id,
                    checkpoint: checkpoint, persistedSequence: 1))
            }
        }
        if let previous = entry.last {
            if previous == checkpoint {
                try await verifyDurableEcho(checkpoint, binding: entry.binding)
                return
            }
            guard checkpoint.sequence == previous.sequence + 1 else { throw StoreIssue.operationConflict }
        } else { guard checkpoint.sequence == 1 else { throw StoreIssue.operationConflict } }
        let persisted = try DownloadLifecycleCheckpoint(itemID: checkpoint.itemID, attemptID: checkpoint.attemptID,
            processEpoch: checkpoint.processEpoch, sequence: checkpoint.sequence + 1, phase: checkpoint.phase,
            effectiveBytes: checkpoint.effectiveBytes, targetBytes: checkpoint.targetBytes,
            operationID: checkpoint.operationID, registration: checkpoint.registration, issue: checkpoint.issue)
        try await store.record(persisted, for: entry.binding)
        entry.last = checkpoint
        entries[checkpoint.itemID] = entry
        if let writeObserver {
            try await writeObserver(.init(boundary: .checkpointCommitted, stableItemID: approved.item.id,
                checkpoint: checkpoint, persistedSequence: persisted.sequence))
        }
    }

    private func verifyDurableEcho(_ value: DownloadLifecycleCheckpoint, binding: TaskJournalAttemptBinding) async throws {
        let history = try await store.history(for: batchID)
        guard let item = history?.items.first(where: { $0.id == binding.itemID }),
              item.currentAttemptID == binding.attemptID,
              let attempt = item.attempts.last, attempt.id == binding.attemptID,
              attempt.processEpoch == binding.processEpoch,
              let last = attempt.checkpoints.last,
              last.sequence == value.sequence + 1, last.phase == value.phase,
              last.effectiveBytes == value.effectiveBytes, last.targetBytes == value.targetBytes,
              last.issue == value.issue,
              value.operationID == nil || attempt.operationID?.rawValue == value.operationID else {
            throw StoreIssue.operationConflict
        }
    }
}
