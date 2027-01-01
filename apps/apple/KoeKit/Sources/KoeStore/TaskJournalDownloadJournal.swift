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
public actor TaskJournalDownloadJournal: DownloadLifecycleJournal, DownloadLifecycleRetirementReceiving {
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
    private var owner: LibraryTaskRuntimeOwner?
    private var activity: LibraryTaskActivity?
    private var lifetimeCall: LibraryTaskRuntimeCall?
    private var reservation: LibraryTaskQuiescence?
    private var coldReference: TaskJournalColdReference?
    private var coldApproval: TaskJournalQueueApproval?
    private var retiredIdentity: UUID?
    private var resolving = false
    private var retiring = false
    private var scopeItems: Set<UUID> = []
    private struct Pending: Sendable {
        let call: LibraryTaskRuntimeCall
        let checkpoint: DownloadLifecycleCheckpoint?
        let previous: DownloadLifecycleCheckpoint?
    }
    private var unresolved: [UUID: Pending] = [:]
    private var failedColdBinding: TaskJournalAttemptBinding?
    private var failedColdCheckpoint: DownloadLifecycleCheckpoint?
    private let coldCommitObserver: (@Sendable (TaskJournalColdCommit) throws -> Void)?


    public init(store: TaskJournalStore, batchID: BatchID = BatchID(),
                writeObserver: (@Sendable (TaskJournalWriteObservation) async throws -> Void)? = nil,
                coldCommitObserver: (@Sendable (TaskJournalColdCommit) throws -> Void)? = nil) {
        self.store = store; self.batchID = batchID; self.writeObserver = writeObserver
        self.coldCommitObserver = coldCommitObserver
    }

    /// Explicit task-boundary action. Ordinary open/history never calls this.
    public func approve(_ items: [TaskJournalQueueApproval]) async throws {
        guard approvals == nil, !preparing, !retiring, !resolving, unresolved.isEmpty, !items.isEmpty, items.count <= ReceiveLimits.maximumListCount,
              Set(items.map(\.runtimeItemID)).count == items.count,
              Set(items.map { $0.item.id }).count == items.count else { throw StoreIssue.invalidRequest }
        preparing = true
        defer { preparing = false }
        scopeItems = Set(items.map(\.runtimeItemID))
        try await ensureWarmCustody()
        let call = try await startCall(checkpoint: nil)
        try await store.prepare()
        try await store.createBatch(batchID, items: items.map(\.item))
        try await finishCall(call)
        approvals = Dictionary(uniqueKeysWithValues: items.map { ($0.runtimeItemID, $0) })
    }

    /// This call is the explicit new authorization. It never starts transport;
    /// the fresh Queue must still run its existing P1/C2 live verification.
    public func authorizeRetry(from previousQueue: DownloadQueue, item previousItem: UUID,
                               approval: TaskJournalQueueApproval) async throws {
        guard approvals == nil, !preparing, !retiring, !resolving, unresolved.isEmpty, approval.historicalMode == .manualRetry else { throw StoreIssue.invalidRequest }
        preparing = true
        defer { preparing = false }
        scopeItems = [approval.runtimeItemID]
        // This warm handoff performs only reads/configuration. Its real await
        // is covered by the lifetime call, not a possibly-committed write token.
        try await ensureWarmCustody()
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
        try Task.checkCancellation()
        try DownloadLifecycleCallContext.retirementRoute?.register(self)
        guard retiredIdentity == nil, !retiring, !resolving, busy.isEmpty,
              approvals?[checkpoint.itemID] != nil else { throw StoreIssue.operationConflict }
        busy.insert(checkpoint.itemID)
        defer { busy.remove(checkpoint.itemID) }
        if reservation != nil {
            try await firstColdCheckpoint(checkpoint)
            return
        }
        guard activity != nil else { throw StoreIssue.operationConflict }
        if let entry = entries[checkpoint.itemID] {
            guard entry.binding.attemptID.rawValue == checkpoint.attemptID,
                  entry.binding.processEpoch == checkpoint.processEpoch,
                  entry.binding.targetBytes == checkpoint.targetBytes else { throw StoreIssue.operationConflict }
            if let last = entry.last {
                if last == checkpoint {
                    // Read-only replay is covered by the live lifetime call.
                    try await verifyDurableEcho(checkpoint, binding: entry.binding)
                    return
                }
                guard checkpoint.sequence == last.sequence + 1 else { throw StoreIssue.operationConflict }
            }
        }
        guard unresolved.isEmpty, failedColdBinding == nil else { throw StoreIssue.writerBusy }
        let previous = entries[checkpoint.itemID]?.last
        let call = try await startCall(checkpoint: checkpoint, previous: previous)
        try await recordActual(checkpoint)
        try await finishCall(call)
    }

    private func recordActual(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        guard let approved = approvals?[checkpoint.itemID],
              checkpoint.targetBytes == approved.item.source.byteCount,
              checkpoint.sequence < UInt64(Int64.max) else { throw StoreIssue.operationConflict }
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

    private func ensureOwner() async throws -> LibraryTaskRuntimeOwner {
        if let owner { return owner }
        let value = try await store.runtimeOwner(); owner = value; return value
    }
    private func ensureWarmCustody() async throws {
        guard retiredIdentity == nil, reservation == nil else { throw StoreIssue.operationConflict }
        let owner = try await ensureOwner()
        if activity == nil { activity = try await store.beginActivity(owner) }
        if lifetimeCall == nil, let activity { lifetimeCall = try await store.beginCall(activity, owner) }
    }
    private func startCall(checkpoint: DownloadLifecycleCheckpoint?, previous: DownloadLifecycleCheckpoint? = nil) async throws -> UUID {
        guard let owner, let activity else { throw StoreIssue.operationConflict }
        let call = try await store.beginCall(activity, owner), id = UUID()
        unresolved[id] = Pending(call: call, checkpoint: checkpoint, previous: previous)
        return id
    }
    private func finishCall(_ id: UUID) async throws {
        guard let owner, let pending = unresolved[id] else { throw StoreIssue.operationConflict }
        try await store.completeCall(pending.call, owner)
        unresolved.removeValue(forKey: id)
    }

    /// Explicit fresh P1 approval, held under an actual exclusive reservation.
    /// This method neither writes an attempt nor asks the source for anything.
    public func authorizeColdRetry(approval: TaskJournalQueueApproval, replacing: AttemptID) async throws {
        try Task.checkCancellation()
        guard approvals == nil, !preparing, !retiring, !resolving, unresolved.isEmpty, retiredIdentity == nil,
              approval.historicalMode == .manualRetry else { throw StoreIssue.invalidRequest }
        preparing = true
        defer { preparing = false }
        let owner = try await ensureOwner()
        let held = try await store.reserve(owner)
        reservation = held
        do {
            try Task.checkCancellation()
            let reference = try await store.coldReference(batchID, item: approval.item, replacing: replacing, newRuntime: approval.runtimeItemID)
            // Preflight is only a row fingerprint. B is freshly read at promotion.
            try Task.checkCancellation()
            coldReference = reference; coldApproval = approval
            scopeItems = [approval.runtimeItemID]
            approvals = [approval.runtimeItemID: approval]
        } catch {
            // No effect started: only this unused reservation can be cancelled.
            try await store.cancelReservation(held, owner)
            reservation = nil
            throw error
        }
    }
    public func cancelColdRetryAuthorization() async throws {
        guard !retiring, !resolving else { throw StoreIssue.writerBusy }
        try await cancelUnusedReservation()
    }
    private func cancelUnusedReservation() async throws {
        guard !preparing, busy.isEmpty, entries.isEmpty, let reservation, let owner else { throw StoreIssue.writerBusy }
        try await store.cancelReservation(reservation, owner)
        self.reservation = nil; coldReference = nil; coldApproval = nil; approvals = nil; scopeItems = []
    }
    private func firstColdCheckpoint(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        try Task.checkCancellation()
        guard let held = reservation, let owner, let reference = coldReference,
              let approved = coldApproval, approved.runtimeItemID == checkpoint.itemID,
              checkpoint.attemptID != reference.attempt.rawValue, checkpoint.sequence == 1,
              checkpoint.phase == .connecting, checkpoint.effectiveBytes == 0,
              checkpoint.targetBytes == approved.item.source.byteCount,
              checkpoint.operationID == nil, checkpoint.registration == nil, checkpoint.issue == nil else { throw StoreIssue.operationConflict }
        let binding = TaskJournalAttemptBinding(batchID: batchID, itemID: approved.item.id,
            attemptID: AttemptID(checkpoint.attemptID), runtimeItemID: checkpoint.itemID,
            processEpoch: checkpoint.processEpoch, targetBytes: checkpoint.targetBytes)
        let persisted = try DownloadLifecycleCheckpoint(itemID: checkpoint.itemID, attemptID: checkpoint.attemptID,
            processEpoch: checkpoint.processEpoch, sequence: 2, phase: .connecting,
            effectiveBytes: 0, targetBytes: checkpoint.targetBytes)
        let promotion = try await store.promoteCold(held, owner: owner, reference: reference,
            item: approved.item, binding: binding, checkpoint: persisted, observer: coldCommitObserver)
        // Store BOTH actual capability values BEFORE result.get(), including failure.
        activity = promotion.activity
        if let call = promotion.unresolvedCall {
            unresolved[UUID()] = Pending(call: call, checkpoint: checkpoint, previous: nil)
            failedColdBinding = binding; failedColdCheckpoint = checkpoint
        }
        reservation = nil
        let actual = try promotion.result.get()
        entries[checkpoint.itemID] = Entry(binding: actual, last: checkpoint)
        lifetimeCall = try await store.beginCall(promotion.activity, owner)
        if let writeObserver {
            try await writeObserver(.init(boundary: .checkpointCommitted, stableItemID: approved.item.id,
                checkpoint: checkpoint, persistedSequence: 2))
        }
    }

    /// No catch/deinit retirement. Only an explicit lookup of actual validated
    /// SQL may resolve a lost acknowledgement. It never retries a write.
    public func resolveUnconfirmedJournal() async throws {
        guard !retiring else { throw StoreIssue.writerBusy }
        try await resolveCalls()
    }
    private func resolveCalls() async throws {
        guard !preparing, !resolving, busy.isEmpty, let owner else { throw StoreIssue.writerBusy }
        resolving = true
        defer { resolving = false }
        for (id, pending) in Array(unresolved) {
            guard let checkpoint = pending.checkpoint else {
                // approve() writes this whole batch in one transaction, so one
                // validated read settles it: all there or never written.
                _ = try await store.history(for: batchID)
                try await store.completeCall(pending.call, owner)
                unresolved.removeValue(forKey: id)
                continue
            }
            if let failedColdBinding, let reference = coldReference {
                let history = try await store.history(for: batchID)
                guard let item = history?.items.first(where: { $0.id == failedColdBinding.itemID }) else { throw StoreIssue.operationConflict }
                if item.currentAttemptID == failedColdBinding.attemptID {
                    entries[checkpoint.itemID] = Entry(binding: failedColdBinding, last: checkpoint)
                    try await verifyDurableEcho(checkpoint, binding: failedColdBinding)
                } else {
                    guard item.currentAttemptID == reference.attempt, item.source == reference.source,
                          item.attempts.last?.processEpoch == reference.epoch,
                          item.attempts.last?.operationID == reference.operation,
                          item.attempts.last?.checkpoints.last?.sequence == reference.sequence,
                          !item.attempts.contains(where: { $0.id == failedColdBinding.attemptID }) else { throw StoreIssue.writerBusy }
                }
                self.failedColdBinding = nil; failedColdCheckpoint = nil
            } else {
                if entries[checkpoint.itemID] == nil { try await reviewUnacknowledgedStart(checkpoint) }
                // Still no entry: history proved that the attempt was never written.
                if let entry = entries[checkpoint.itemID] {
                    do {
                        try await verifyDurableEcho(checkpoint, binding: entry.binding)
                        var confirmed = entry; confirmed.last = checkpoint
                        entries[checkpoint.itemID] = confirmed
                    } catch {
                        let history = try await store.history(for: batchID)
                        guard let item = history?.items.first(where: { $0.id == entry.binding.itemID }),
                              item.currentAttemptID == entry.binding.attemptID,
                              let last = item.attempts.last?.checkpoints.last,
                              last.sequence == checkpoint.sequence,
                              last.phase == (pending.previous?.phase ?? .waiting),
                              last.effectiveBytes == (pending.previous?.effectiveBytes ?? 0) else { throw StoreIssue.writerBusy }
                    }
                }
            }
            try await store.completeCall(pending.call, owner)
            unresolved.removeValue(forKey: id)
        }
    }

    // A first or warm-retry start failed before its binding was returned. Adopt
    // the attempt if history holds it; return without one only if history shows
    // the item exactly as it was before. Anything else stays unknown and busy.
    private func reviewUnacknowledgedStart(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        let history = try await store.history(for: batchID), attempt = AttemptID(checkpoint.attemptID)
        guard let approved = approvals?[checkpoint.itemID],
              let item = history?.items.first(where: { $0.id == approved.item.id }),
              item.source == approved.item.source else { throw StoreIssue.writerBusy }
        if item.currentAttemptID == attempt {
            guard item.attempts.last?.processEpoch == checkpoint.processEpoch else { throw StoreIssue.writerBusy }
            entries[checkpoint.itemID] = Entry(binding: TaskJournalAttemptBinding(batchID: batchID, itemID: item.id,
                attemptID: attempt, runtimeItemID: checkpoint.itemID, processEpoch: checkpoint.processEpoch,
                targetBytes: checkpoint.targetBytes), last: nil)
            retryContexts.removeValue(forKey: checkpoint.itemID)
            return
        }
        guard !item.attempts.contains(where: { $0.id == attempt }) else { throw StoreIssue.writerBusy }
        if let previous = retryContexts[checkpoint.itemID] {
            guard let last = item.attempts.last, last.id.rawValue == previous.attemptID,
                  last.processEpoch == previous.processEpoch, last.operationID?.rawValue == previous.operationID,
                  last.checkpoints.last?.sequence == previous.journalSequence + 1 else { throw StoreIssue.writerBusy }
        } else { guard item.attempts.isEmpty else { throw StoreIssue.writerBusy } }
    }

    public func retireQueue(_ proof: DownloadQueueRetirement) async throws {
        if let retiredIdentity {
            guard retiredIdentity == proof.identity else { throw StoreIssue.operationConflict }; return
        }
        guard !preparing, !retiring, !resolving, busy.isEmpty,
              scopeItems.isSubset(of: Set(proof.runtimeItems)) else { throw StoreIssue.writerBusy }
        retiring = true
        defer { retiring = false }
        if reservation != nil { try await cancelUnusedReservation(); retiredIdentity = proof.identity; return }
        // Approval failed before it took the library, for example because that was
        // closed. Entries and calls exist only with an activity: nothing to give back.
        if activity == nil, unresolved.isEmpty, entries.isEmpty { retiredIdentity = proof.identity; return }
        guard let owner, let activity else { throw StoreIssue.writerBusy }
        if !unresolved.isEmpty { try await resolveCalls() }
        guard unresolved.isEmpty else { throw StoreIssue.writerBusy }
        for (runtime, entry) in entries {
            // A never-started sealed item has no transport context; manually
            // acknowledged journal calls are already complete. No activity may
            // write again after this method seals the adapter.
            guard let terminal = proof.terminalAttempts.first(where: { $0.runtimeItemID == runtime }) else { continue }
            guard terminal.attemptID == entry.binding.attemptID.rawValue,
                  terminal.processEpoch == entry.binding.processEpoch else { throw StoreIssue.operationConflict }
            if let last = entry.last, terminal.journalSequence != last.sequence {
                try await verifyDurableEcho(last, binding: entry.binding)
            }
        }
        if let call = lifetimeCall { try await store.completeCall(call, owner); lifetimeCall = nil }
        try await store.retireActivity(activity, owner)
        self.activity = nil; retiredIdentity = proof.identity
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
