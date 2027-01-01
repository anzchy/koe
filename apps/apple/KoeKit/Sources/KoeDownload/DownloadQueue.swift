import Foundation
import KoeProtocol

// Optional resource lifecycle for managed adapters. It releases capabilities,
// never durable facts or files; old policy adapters remain source compatible.
public protocol ManagedDownloadResourceReleasing: Sendable {
    func releaseResources(_ context: ManagedDownloadContext) async
}

// One actor owns queue state, reception, timer generations and publication. No
// connection implementation, global state, database, automatic retry or device I/O.
public actor DownloadQueue: DownloadProviding {
    private var ledger = DownloadBatchLedger()
    private let source: any DownloadSource
    private let directory: DownloadDirectory
    private let clock: any DownloadClock
    private let timing: DownloadTiming
    private let publicationProbe: DownloadPublicationProbe?
    private var preparedObservation: DownloadPreparedPublication?
    private var experimentalPublicationOwner: UUID?
    private let managedPolicy: (any ManagedDownloadPolicy)?
    private let lifecycleJournal: (any DownloadLifecycleJournal)?
    // Queue-local observation identity only: no clock origin or retry grant.
    // Legacy nil callers allocate no epoch and take no additional suspension.
    private let lifecycleEpoch: UUID?
    private var lifecycleSequence: UInt64 = 0
    private var lifecyclePhase: DownloadLifecyclePhase?
    private var lifecycleBytes: UInt64 = 0
    private var lifecycleOperation: UUID?
    private var lifecycleFailed = false
    private var lifecycleWriting: UUID?
    private var lifecycleWriteWaiters: [CheckedContinuation<Void, Never>] = []
    private var lifecycleTerminalIssue: DownloadIssue?
    private var lifecycleC2Began = false
    private var terminalRetryContexts: [UUID: DownloadTerminalRetryContext] = [:]
    private var retiredRetryItems: Set<UUID> = []
    private var lifecycleSealed = false
    private var lifecycleIdentity: UUID?
    private var lifecycleRoute: DownloadLifecycleRetirementRoute?
    private enum LifecycleScope { case starting, receiving, publication, closing }

    private func lifecycleOwner(_ id: UUID, _ token: UUID, generation: UUID,
                                lease: UUID?, scope: LifecycleScope) throws {
        guard active == id, attempt == token else { throw DownloadIssue.staleAttempt }
        switch scope {
        case .starting:
            try startingOwner(id, token, controlGeneration: generation, controlLease: lease,
                              request: ledger.items.first(where: { $0.id == id })?.request)
        case .receiving:
            guard !starting, !ending, !terminalStarted, !cancellationRequested, !Task.isCancelled,
                  controlEpoch == generation else { throw DownloadIssue.cancelled }
            // Reserving a target's preflight lease does not yet cancel this
            // receiver. Only the validated switch/cancel changes its owner.
        case .publication:
            guard !ending, !terminalStarted else { throw DownloadIssue.staleAttempt }
            // A cancellation JOIN of C2's existing publication owner must not
            // invent a different cancellation/publication decision.
            let joined = managedOwner == token && cancellationRequested && managedPermit != nil
            guard joined || (!cancellationRequested && !Task.isCancelled && controlEpoch == generation) else { throw DownloadIssue.cancelled }
        case .closing:
            guard ending, terminalStarted,
                  (controlEpoch == generation && control?.id == lease) || cancellationRequested || pendingCopy != nil else { throw DownloadIssue.staleAttempt }
        }
    }

    // One in-flight durable write, no per-packet task pool. At most 2048 byte
    // samples for a 128 MiB item, plus the finite real stage/metadata boundaries.
    // UI progress throttling is deliberately independent of this acknowledgement.
    private func persistLifecycle(_ token: UUID, phase: DownloadLifecyclePhase, bytes: UInt64,
                                  scope: LifecycleScope, registration: ManagedRegistrationAcknowledgement? = nil,
                                  issue: DownloadIssue? = nil) async throws {
        guard let journal = lifecycleJournal, let epoch = lifecycleEpoch, let id = active,
              let item = ledger.items.first(where: { $0.id == id }), lifecycleSequence > 0,
              !lifecycleFailed, lifecycleWriting == nil else { throw DownloadIssue.storageFailure }
        let generation = controlEpoch, lease = control?.id
        try lifecycleOwner(id, token, generation: generation, lease: lease, scope: scope)
        let operation = registration?.operationID ?? managedPermit?.operationID ?? lifecycleOperation
        if phase == lifecyclePhase, operation == lifecycleOperation, registration == nil, issue == nil,
           bytes == lifecycleBytes || (bytes < item.request.entry.byteCount && bytes >= lifecycleBytes && bytes - lifecycleBytes < 65_536) { return }
        guard lifecycleSequence < UInt64(Int64.max) - 1 else { throw DownloadIssue.storageFailure }
        let sequence = lifecycleSequence + 1, write = UUID()
        let checkpoint = try DownloadLifecycleCheckpoint(itemID: id, attemptID: token, processEpoch: epoch,
            sequence: sequence, phase: phase, effectiveBytes: bytes, targetBytes: item.request.entry.byteCount,
            operationID: operation, registration: registration, issue: issue)
        lifecycleWriting = write
        defer {
            if lifecycleWriting == write {
                lifecycleWriting = nil
                let waiting = lifecycleWriteWaiters; lifecycleWriteWaiters.removeAll()
                for waiter in waiting { waiter.resume() }
            }
        }
        do {
            if case .closing = scope {
                // close cancelled its reader: terminal durability is a cleanup
                // barrier and must not inherit that cooperative cancellation.
                let route = lifecycleRoute
                try await Task.detached { try await downloadRecordLifecycle(journal, checkpoint, route: route) }.value
            } else { try await downloadRecordLifecycle(journal, checkpoint, route: lifecycleRoute) }
        } catch {
            if active == id, attempt == token {
                lifecycleFailed = true; paused = true
                if pendingCopy != nil { history[id, default: []].append(.storageFailure) }
                emit(.issue(id, .storageFailure))
            }
            throw DownloadIssue.storageFailure
        }
        // Commit advanced SQL even if cancellation joined while awaiting ack.
        // Account for that sequence BEFORE the post-await owner check; close
        // joins this write and must never reuse its committed sequence.
        if active == id, attempt == token {
            lifecycleSequence = sequence; lifecyclePhase = phase
            lifecycleBytes = bytes; lifecycleOperation = operation
        }
        try lifecycleOwner(id, token, generation: generation, lease: lease, scope: scope)
    }

    private func lifecycleNow(_ token: UUID, scope: LifecycleScope) async throws -> Duration {
        guard let id = active else { throw DownloadIssue.staleAttempt }
        let generation = controlEpoch, lease = control?.id
        try lifecycleOwner(id, token, generation: generation, lease: lease, scope: scope)
        let now = await clock.elapsed()
        try lifecycleOwner(id, token, generation: generation, lease: lease, scope: scope)
        return now
    }
    private var managedContext: ManagedDownloadContext?
    private var managedPermit: ManagedDownloadPermit?
    private var managedPlan: ManagedPublicationPlan?
    private var managedOwner: UUID?
    private var managedSyncFailed = false
    private var managedReviewOwner: UUID?
    private var managedSourceTouched = false
    private struct ManagedRecord {
        let context: ManagedDownloadContext
        let permit: ManagedDownloadPermit
        let plan: ManagedPublicationPlan
        let material: DownloadPreparedPublication
        let reception: DownloadReception
        let copy: LocalCopy
    }
    // Complete but not published: retained ownership is distinct from a saved
    // copy. Only an explicit successful local review enables skip/from-zero retry.
    private struct ManagedPreparedRecord {
        let context: ManagedDownloadContext
        let permit: ManagedDownloadPermit
        let plan: ManagedPublicationPlan
        let material: DownloadPreparedPublication
        let reception: DownloadReception
    }
    private var managedPrepared: [UUID: ManagedPreparedRecord] = [:]
    private var managedReviewed: Set<UUID> = []
    // A cancelled, locally reviewed unpublished item keeps its lightweight fact,
    // but no longer owns capabilities or blocks other explicitly started work.
    private var managedCancelledReviews: Set<UUID> = []
    private var managedRecords: [UUID: ManagedRecord] = [:]
    private var managedResults: [UUID: ManagedRegistrationAcknowledgement] = [:]
    private var active: UUID?
    private var attempt: UUID?
    private var reception: DownloadReception?
    private var reader: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var flush: Task<Void, Never>?
    private var starting = false
    private var ending = false
    private var terminalStarted = false
    private var paused = false
    private var selectionsInvalid = false
    private var cancellationRequested = false
    private var pendingCopy: LocalCopy?
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [UUID: AsyncStream<DownloadQueueEvent>.Continuation] = [:]
    private var itemObservers: [UUID: [UUID: AsyncThrowingStream<DownloadEvent, Error>.Continuation]] = [:]
    private var reports: [UUID: DownloadReport] = [:]
    private var history: [UUID: [DownloadIssue]] = [:]
    private var lastProgress: Duration?
    private var progressDirty = false
    private struct ControlLease {
        let id: UUID
        let epoch: UUID
        let target: UUID
        let request: DownloadRequest
        let active: UUID?
        let attempt: UUID?
    }
    private var control: ControlLease?
    private var controlEpoch = UUID()

    public init(source: any DownloadSource, directory: DownloadDirectory, clock: any DownloadClock = MonotonicDownloadClock(), timing: DownloadTiming = DownloadTiming(), publicationProbe: DownloadPublicationProbe? = nil, managedPolicy: (any ManagedDownloadPolicy)? = nil, lifecycleJournal: (any DownloadLifecycleJournal)? = nil) {
        self.source = source; self.directory = directory.forExperiment(publicationProbe?.experiment); self.clock = clock; self.timing = timing
        self.publicationProbe = publicationProbe; self.managedPolicy = managedPolicy
        self.lifecycleJournal = lifecycleJournal
        self.lifecycleEpoch = lifecycleJournal.map { _ in UUID() }
        self.lifecycleIdentity = lifecycleJournal.map { _ in UUID() }
        self.lifecycleRoute = lifecycleJournal.map { _ in DownloadLifecycleRetirementRoute() }
    }
    private func observePublicationProbe(_ phase: DownloadPublicationProbePhase, _ context: DownloadPublicationProbeContext) async {
        guard let publicationProbe else { return }
        if publicationProbe.experiment == .synchronousThreadBridge {
            publicationProbe.synchronous?(phase, context)
            await publicationProbe.asynchronous?(phase, context)
        } else { await publicationProbe.observe(phase, context) }
    }
    private var managedPending: Bool {
        managedResults.contains { !$0.value.permitsContinuation && !managedCancelledReviews.contains($0.key) }
    }
    private func settleCancelledManagedReview(_ id: UUID) {
        guard ledger.items.first(where: { $0.id == id })?.state == .cancelled,
              managedReviewed.contains(id), managedRecords[id] == nil,
              managedPrepared[id] != nil, managedResults[id]?.state == .pendingReview else { return }
        // Only successful LOCAL review plus terminal cancellation releases the
        // blocker. A saved/unknown registration or an unreviewed part stays held.
        managedCancelledReviews.insert(id); managedReviewed.remove(id)
        managedPrepared.removeValue(forKey: id)
        paused = true // never an automatic resume or restoration of authorization
    }
    public func managedRegistration(for id: UUID) -> ManagedRegistrationAcknowledgement? { managedResults[id] }
    private func startingOwner(_ id: UUID, _ token: UUID, controlGeneration: UUID? = nil,
                               controlLease: UUID? = nil, request: DownloadRequest? = nil) throws {
        guard active == id, attempt == token, starting, !ending, !terminalStarted,
              !cancellationRequested, !Task.isCancelled else { throw DownloadIssue.cancelled }
        if let controlGeneration {
            guard controlEpoch == controlGeneration, control?.id == controlLease,
                  let item = ledger.items.first(where: { $0.id == id }), item.state == .connecting,
                  item.request == request else { throw DownloadIssue.cancelled }
            guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        }
    }
    private func publicationOwner(_ id: UUID, _ token: UUID, _ permit: ManagedDownloadPermit) throws {
        guard active == id, attempt == token, managedOwner == token, managedPermit?.id == permit.id, managedPermit?.operationID == permit.operationID,
              managedContext?.itemID == id, !ending, !terminalStarted else { throw DownloadIssue.staleAttempt }
    }
    public func reconcileManaged(_ id: UUID) async throws -> ManagedRegistrationAcknowledgement {
        guard !lifecycleSealed else { throw DownloadIssue.staleAttempt }
        guard retiredRetryItems.isEmpty else { throw DownloadIssue.staleAttempt }
        guard active == nil, !starting, !ending, managedReviewOwner == nil, let policy = managedPolicy else { throw DownloadIssue.busy }
        if let completed = managedResults[id], completed.permitsContinuation, managedRecords[id] == nil { return completed }
        if managedCancelledReviews.contains(id), let reviewed = managedResults[id] { return reviewed }
        let review = UUID(); managedReviewOwner = review
        defer { if managedReviewOwner == review { managedReviewOwner = nil } }
        guard let record = managedRecords[id] else {
            guard let prepared = managedPrepared[id] else { throw DownloadIssue.busy }
            try prepared.permit.directory.validateNow()
            let local = try await policy.lookup(prepared.context, permit: prepared.permit, plan: prepared.plan)
            guard managedReviewOwner == review, active == nil, !starting, !ending,
                  managedPrepared[id]?.permit.id == prepared.permit.id,
                  local.operationID == prepared.permit.operationID, local.attemptID == prepared.context.attemptID,
                  !local.permitsContinuation else { throw DownloadIssue.stateUnknown }
            try prepared.permit.directory.validateNow()
            // Querying does not publish the complete part or send another request.
            let result = ManagedRegistrationAcknowledgement(operationID: local.operationID, attemptID: local.attemptID, state: .pendingReview)
            managedResults[id] = result; managedReviewed.insert(id)
            settleCancelledManagedReview(id)
            return result
        }
        let resolved = try await policy.lookup(record.context, permit: record.permit, plan: record.plan)
        guard managedReviewOwner == review, active == nil, !starting, !ending, managedRecords[id]?.permit.id == record.permit.id else { throw DownloadIssue.busy }
        var result = resolved
        if !result.permitsContinuation {
            result = try await policy.commit(record.context, permit: record.permit, plan: record.plan, copy: record.copy)
            guard managedReviewOwner == review, active == nil, !starting, !ending, managedRecords[id]?.permit.id == record.permit.id else { throw DownloadIssue.busy }
        }
        guard result.operationID == record.permit.operationID, result.attemptID == record.context.attemptID else { throw DownloadIssue.stateUnknown }
        if result.permitsContinuation {
            do { try record.reception.finalizeManaged(record.material, plan: record.plan, permit: record.permit) }
            catch { result = .init(operationID: result.operationID, attemptID: result.attemptID, state: result.state, recordingID: result.recordingID, copyID: result.copyID, requiresReview: true) }
        }
        if result.permitsContinuation { managedRecords.removeValue(forKey: id); managedPrepared.removeValue(forKey: id) }
        managedResults[id] = result // Explicit start remains required, never auto advance.
        if let old = reports[id] { publishReport(id, DownloadReport(download: old.download, retention: old.retention, registration: result)) }
        return result
    }
    @discardableResult public func enqueue(_ request: DownloadRequest) throws -> UUID {
        guard !lifecycleSealed else { throw DownloadIssue.staleAttempt }
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        guard managedPolicy == nil || publicationProbe?.experiment == nil else { throw DownloadIssue.invalidTransfer }
        guard request.entry.byteCount > 0, request.entry.byteCount <= ReceiveLimits.maximumFileBytes else { throw DownloadIssue.invalidSize }
        guard timing.stalledAfter > .zero, timing.completionAfter > .zero, timing.progressInterval >= .milliseconds(200) else { throw DownloadIssue.invalidTransfer }
        guard case .verifiedSerial(let serial) = request.session.identity, !serial.isEmpty else { throw DownloadIssue.reselectRequired }
        do { _ = try downloadMetadata(request.entry) } catch { throw DownloadIssue.invalidTransfer }
        return try ledger.append(request)
    }
    public func snapshot() -> DownloadBatchSnapshot {
        var result = ledger.snapshot
        if paused, active == nil, result.items.contains(where: { $0.state == .waiting }) { result.state = .paused }
        if managedPending, active == nil { result.state = .paused }
        return result
    }
    public func report(for id: UUID) -> DownloadReport? { reports[id] }
    public func failureHistory(for id: UUID) -> [DownloadIssue] { history[id] ?? [] }

    /// Explicit one-time handoff to a freshly authorized Queue. The callback
    /// only validates/configures the recipient; it must not send or create an
    /// attempt. On success this old runtime item can never acquire an owner again.
    public func withTerminalRetryGuard<Value: Sendable>(_ id: UUID,
        _ body: @Sendable (DownloadTerminalRetryContext) async throws -> Value) async throws -> Value {
        guard !Task.isCancelled, !retiredRetryItems.contains(id), control == nil, managedReviewOwner == nil,
              active == nil, attempt == nil, !starting, !ending, !terminalStarted,
              managedOwner == nil, lifecycleWriting == nil,
              let item = ledger.items.first(where: { $0.id == id }), item.state == .failed || item.state == .cancelled,
              let context = terminalRetryContexts[id], context.journalConfirmed, !context.physicalSaved else {
            throw DownloadIssue.busy
        }
        let owner = UUID(), generation = controlEpoch
        managedReviewOwner = owner
        defer { if managedReviewOwner == owner { managedReviewOwner = nil } }
        let result = try await body(context)
        guard !Task.isCancelled, managedReviewOwner == owner, controlEpoch == generation,
              active == nil, attempt == nil, !starting, !ending, managedOwner == nil, lifecycleWriting == nil,
              ledger.items.first(where: { $0.id == id })?.state == item.state else { throw DownloadIssue.staleAttempt }
        retiredRetryItems.insert(id)
        try await sealLifecycle(owningReview: owner)
        return result
    }
    /// An idle/report/shutdown return is not proof: this method seals all
    /// future transport paths BEFORE notifying the actual durable adapter.
    public func retireLifecycle() async throws { try await sealLifecycle(owningReview: nil) }
    private func sealLifecycle(owningReview owner: UUID?) async throws {
        guard let journal = lifecycleJournal, let identity = lifecycleIdentity,
              active == nil, attempt == nil, !starting, !ending, !terminalStarted,
              lifecycleWriting == nil, managedOwner == nil, control == nil,
              managedReviewOwner == owner else { throw DownloadIssue.busy }
        lifecycleSealed = true
        let proof = DownloadQueueRetirement(identity: identity, runtimeItems: ledger.items.map(\.id),
            terminalAttempts: Array(terminalRetryContexts.values))
        if let receiver = journal as? any DownloadLifecycleRetirementReceiving {
            // Explicit wrappers own forwarding: never bypass an omitted notify.
            try await receiver.retireQueue(proof)
        } else if let lifecycleRoute {
            // Ordinary await-forwarding preserves this actual call context even
            // across actor wrappers. A detached/lost context remains conservative.
            try await lifecycleRoute.forward(proof)
        } else { throw DownloadIssue.stateUnknown }
        // No old-owner mutation after this suspension. Retry of the notification
        // is possible after an explicit durable echo, but this Queue never restarts.
    }
    // completed is download-only. Card retention is always an independent report.
    public func allRetentionConfirmed() -> Bool {
        !ledger.items.isEmpty && ledger.items.allSatisfy { reports[$0.id]?.retention.status == .present && $0.state == .saved }
    }
    public func updates() -> AsyncStream<DownloadQueueEvent> {
        let id = UUID(), pair = AsyncStream<DownloadQueueEvent>.makeStream()
        observers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return pair.stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func emit(_ event: DownloadQueueEvent) { for observer in observers.values { observer.yield(event) } }
    private func state(_ id: UUID, _ value: DownloadItemState) {
        try? ledger.update(id, state: value); emit(.state(id, value))
    }
    public func events(for request: DownloadRequest) async -> AsyncThrowingStream<DownloadEvent, Error> {
        do {
            guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
            // Automatic submission is not an implicit resume/recovery command.
            // Normal active/success-closing transfers may queue another item; a
            // cancellation/failure pause or an outstanding control lease may not.
            guard !paused, control == nil, managedReviewOwner == nil, ledger.snapshot.unresolvedFailures == 0 else { throw DownloadIssue.busy }
            let id = try enqueue(request)
            let stream = observe(id)
            Task { await self.startObservedItem(id) }
            return stream
        } catch {
            let pair = AsyncThrowingStream<DownloadEvent, Error>.makeStream()
            pair.continuation.finish(throwing: error)
            return pair.stream
        }
    }
    private func startObservedItem(_ id: UUID) async {
        guard ledger.items.first(where: { $0.id == id })?.state == .waiting else { return }
        if selectionsInvalid { rejectWaitingItem(id, issue: .reselectRequired); return }
        // Already accepted items remain part of their batch. An earlier failure
        // deliberately pauses that batch until explicit retry/skip/cancel.
        guard !paused, active == nil, !starting, !ending, !terminalStarted, control == nil else { return }
        do { try await start() }
        catch { rejectWaitingItem(id, issue: error as? DownloadIssue ?? .stateUnknown) }
    }
    private func rejectWaitingItem(_ id: UUID, issue: DownloadIssue) {
        guard ledger.items.first(where: { $0.id == id })?.state == .waiting else { return }
        paused = true
        history[id, default: []].append(issue)
        state(id, .failed); emit(.issue(id, issue))
        publishReport(id, DownloadReport(download: .failed(.interrupted), retention: RetentionResult(status: .unknown)))
    }
    private func latchInvalidSelections() {
        guard !selectionsInvalid else { return }
        selectionsInvalid = true; paused = true
        for item in ledger.items where item.state == .waiting { rejectWaitingItem(item.id, issue: .reselectRequired) }
    }
    // The queue owns queued work. Detaching an observation stream must not
    // implicitly cancel a transfer or pause unrelated accepted items; cancellation
    // is an explicit cancelItem/cancel command, independent of UI subscription life.
    public func events(for id: UUID) -> AsyncThrowingStream<DownloadEvent, Error> { observe(id) }
    private func observe(_ id: UUID) -> AsyncThrowingStream<DownloadEvent, Error> {
        let pair = AsyncThrowingStream<DownloadEvent, Error>.makeStream()
        guard ledger.items.contains(where: { $0.id == id }) else { pair.continuation.finish(throwing: DownloadIssue.stateUnknown); return pair.stream }
        if let report = reports[id] { pair.continuation.yield(.finished(report)); pair.continuation.finish(); return pair.stream }
        let observer = UUID()
        itemObservers[id, default: [:]][observer] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeItemObserver(observer, from: id) }
        }
        return pair.stream
    }
    private func removeItemObserver(_ observer: UUID, from id: UUID) { itemObservers[id]?.removeValue(forKey: observer) }
    private func emitItem(_ id: UUID, _ event: DownloadEvent) {
        for observer in itemObservers[id]?.values ?? [:].values { observer.yield(event) }
    }
    private func publishReport(_ id: UUID, _ report: DownloadReport) {
        let changed = reports[id] != report
        reports[id] = report
        if changed { emit(.report(id, report)) }
        if let observers = itemObservers.removeValue(forKey: id) {
            for observer in observers.values { observer.yield(.finished(report)); observer.finish() }
        }
    }
    private func cancelledReport(_ id: UUID) {
        publishReport(id, DownloadReport(download: .cancelled, retention: RetentionResult(status: .unknown), registration: managedResults[id]))
    }
    public func start() async throws {
        guard !lifecycleSealed else { throw DownloadIssue.staleAttempt }
        guard retiredRetryItems.isEmpty else { throw DownloadIssue.staleAttempt }
        guard control == nil, managedReviewOwner == nil else { throw DownloadIssue.busy }
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        guard active == nil, !starting, !ending, !managedPending, ledger.snapshot.unresolvedFailures == 0 else { throw DownloadIssue.busy }
        paused = false
        await advance()
    }
    private func verificationResult(_ request: DownloadRequest) async throws -> DownloadVerification {
        let result: DownloadVerification
        do { result = try await source.verify(request) }
        catch is CancellationError { throw DownloadIssue.cancelled }
        catch { throw DownloadIssue.stateUnknown }
        // Definite safety facts outlive the control lease and the requesting task.
        // Latch before cancellation/generation/target checks can discard a result.
        if case .changed = result { latchInvalidSelections() }
        guard !Task.isCancelled else { throw DownloadIssue.cancelled }
        return result
    }
    private func acceptVerification(_ result: DownloadVerification) throws {
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        switch result {
        case .unchanged: return
        case .changed: latchInvalidSelections(); throw DownloadIssue.reselectRequired
        case .unknown: throw DownloadIssue.stateUnknown
        }
    }
    private func verify(_ request: DownloadRequest) async throws {
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        try acceptVerification(await verificationResult(request))
    }
    // Ownership is acquired before the first await and retained through dispatch.
    // Cancellation invalidates the generation but does not let a competing control
    // operation steal a suspended verifier's lease.
    private func reserveControl(_ id: UUID, state expected: DownloadItemState, idle: Bool, reviewed: Bool = false) throws -> ControlLease {
        guard !lifecycleSealed else { throw DownloadIssue.staleAttempt }
        guard retiredRetryItems.isEmpty else { throw DownloadIssue.staleAttempt }
        let locallyReviewed = reviewed && managedReviewed.contains(id) && managedRecords[id] == nil &&
            managedResults.filter { $0.key != id && !managedCancelledReviews.contains($0.key) }.values.allSatisfy { $0.permitsContinuation }
        guard control == nil, !starting, !ending, !terminalStarted, managedOwner == nil, managedReviewOwner == nil, (!managedPending || locallyReviewed), !idle || active == nil else { throw DownloadIssue.busy }
        guard let item = ledger.items.first(where: { $0.id == id }), item.state == expected else { throw DownloadIssue.stateUnknown }
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        let lease = ControlLease(id: UUID(), epoch: controlEpoch, target: id, request: item.request, active: active, attempt: attempt)
        control = lease
        return lease
    }
    private func validateControl(_ lease: ControlLease, state expected: DownloadItemState, afterClosing: Bool = false) throws {
        guard !Task.isCancelled else { throw DownloadIssue.cancelled }
        guard control?.id == lease.id, controlEpoch == lease.epoch,
              let item = ledger.items.first(where: { $0.id == lease.target }), item.state == expected, item.request == lease.request,
              !starting, !ending, !terminalStarted,
              active == (afterClosing ? nil : lease.active), attempt == (afterClosing ? nil : lease.attempt) else { throw DownloadIssue.stateUnknown }
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
    }
    private func releaseControl(_ lease: ControlLease) {
        guard control?.id == lease.id else { return }
        control = nil
        if !paused, !selectionsInvalid, active == nil, !starting, !ending { Task { await self.advance() } }
    }
    private func advance(owning lease: UUID? = nil) async {
        guard !lifecycleSealed else { return }
        guard retiredRetryItems.isEmpty else { return }
        guard control?.id == lease else { return }
        guard !paused, !selectionsInvalid, active == nil, !ending, ledger.snapshot.unresolvedFailures == 0,
              let item = ledger.items.first(where: { $0.state == .waiting }) else { return }
        let token = UUID()
        let journalControlEpoch = lifecycleJournal.map { _ in controlEpoch }
        active = item.id; attempt = token; starting = true; cancellationRequested = false; terminalStarted = false; managedSourceTouched = false
        if lifecycleJournal != nil {
            lifecycleSequence = 0; lifecyclePhase = nil; lifecycleBytes = 0
            lifecycleOperation = nil; lifecycleFailed = false; lifecycleTerminalIssue = nil
            lifecycleC2Began = false
        }
        state(item.id, .connecting)
        await publishProgress()
        do {
            let context = ManagedDownloadContext(itemID: item.id, attemptID: token, request: item.request, directory: directory.root)
            if let journal = lifecycleJournal, let epoch = lifecycleEpoch {
                try startingOwner(item.id, token, controlGeneration: journalControlEpoch,
                                  controlLease: lease, request: item.request)
                do {
                    let checkpoint = try DownloadLifecycleCheckpoint(itemID: item.id, attemptID: token,
                        processEpoch: epoch, sequence: 1, phase: .connecting,
                        effectiveBytes: 0, targetBytes: item.request.entry.byteCount)
                    try await downloadRecordLifecycle(journal, checkpoint, route: lifecycleRoute)
                    lifecycleSequence = 1; lifecyclePhase = .connecting; lifecycleBytes = 0
                } catch {
                    lifecycleFailed = true; paused = true
                    throw DownloadIssue.storageFailure
                }
                try startingOwner(item.id, token, controlGeneration: journalControlEpoch,
                                  controlLease: lease, request: item.request)
            }
            if let policy = managedPolicy {
                managedContext = context
                if lifecycleJournal != nil { lifecycleC2Began = true }
                do {
                    let permit = try await policy.begin(context)
                    try startingOwner(item.id, token, controlGeneration: journalControlEpoch, controlLease: lease, request: item.request)
                    guard permit.itemID == item.id, permit.attemptID == token, permit.directory.matches(directory.root) else { throw DownloadIssue.staleAttempt }
                    managedPermit = permit
                    if lifecycleJournal != nil {
                        try await persistLifecycle(token, phase: .connecting, bytes: 0, scope: .starting)
                        try startingOwner(item.id, token, controlGeneration: journalControlEpoch, controlLease: lease, request: item.request)
                    }
                } catch {
                    if publicationProbe != nil { await observePublicationProbe(.beforeRequest, .init(itemID: item.id, attemptID: token, request: item.request, directory: directory.root)) }
                    throw error
                }
            }
            try managedPermit?.directory.validateNow()
            if managedPolicy != nil { managedSourceTouched = true }
            try await verify(item.request)
            try startingOwner(item.id, token, controlGeneration: journalControlEpoch, controlLease: lease, request: item.request)
            if publicationProbe != nil {
                await observePublicationProbe(.beforeRequest, .init(itemID: item.id, attemptID: token, request: item.request, directory: directory.root))
                try startingOwner(item.id, token, controlGeneration: journalControlEpoch, controlLease: lease, request: item.request)
            }
            if let policy = managedPolicy, let permit = managedPermit {
                try await policy.validateRequest(context, permit: permit); try startingOwner(item.id, token, controlGeneration: journalControlEpoch, controlLease: lease, request: item.request)
                try permit.directory.validateNow()
            }
            let transfer = try await source.begin(item.request, attempt: token)
            if journalControlEpoch != nil {
                try startingOwner(item.id, token, controlGeneration: journalControlEpoch,
                                  controlLease: lease, request: item.request)
            }
            guard !cancellationRequested, !Task.isCancelled else { throw DownloadIssue.cancelled }
            guard transfer.outcome == .sent else { throw DownloadIssue.sendUnconfirmed }
            let now = await clock.elapsed()
            if managedPolicy != nil || journalControlEpoch != nil { try startingOwner(item.id, token, controlGeneration: journalControlEpoch, controlLease: lease, request: item.request) }
            guard !cancellationRequested else { throw DownloadIssue.cancelled }
            let actualDirectory = try managedPermit.map { try directory.forManaged($0.directory) } ?? directory
            reception = try DownloadReception(request: item.request, directory: actualDirectory, at: now, timing: timing)
            starting = false
            state(item.id, .receiving)
            if lifecycleJournal != nil {
                try await persistLifecycle(token, phase: .receiving, bytes: 0, scope: .receiving)
            }
            armTimer(token)
            reader = Task { [weak self] in
                do {
                    for try await event in transfer.input { await self?.receive(event, owner: token) }
                    await self?.streamEnded(token)
                } catch { await self?.streamFailed(token, error: error) }
            }
        } catch {
            // A late journal/C2 callback must not clear a replacement owner's
            // starting flag or close its resources. Nil keeps the old path.
            if lifecycleJournal != nil, active != item.id || attempt != token { return }
            starting = false
            let issue = cancellationRequested || Task.isCancelled ? DownloadIssue.cancelled : (error as? DownloadIssue ?? .sendUnconfirmed)
            await fail(token, issue: issue)
        }
    }
    private func receive(_ event: DownloadInput, owner: UUID) async {
        guard owner == attempt, !ending, !terminalStarted, let id = active, let reception else { return }
        let now = await clock.elapsed()
        guard owner == attempt, !ending, !terminalStarted else { return }
        do {
            switch event {
            case .bytes(let binding, let data):
                guard binding == owner else { return } // old attempts never contaminate a new reception
                let old = reception.received
                try reception.feed(data, at: now)
                try ledger.update(id, received: reception.received)
                if reception.received > old {
                    emit(.bytesAccounted(id, reception.received))
                    emitItem(id, .effectiveBytes(received: reception.received, target: reception.target))
                    await publishProgress()
                }
                guard owner == attempt, !ending, !terminalStarted else { return }
                if reception.awaitingCompletion { state(id, .awaitingCompletion) }
                else if reception.completeSignal { state(id, .awaitingWindowEnd) }
                if lifecycleJournal != nil {
                    let phase: DownloadLifecyclePhase = reception.awaitingCompletion ? .awaitingCompletion : (reception.completeSignal ? .awaitingWindowEnd : .receiving)
                    try await persistLifecycle(owner, phase: phase, bytes: reception.received, scope: .receiving)
                }
                armTimer(owner)
            case .windowEnded(let binding):
                guard binding == owner else { return }
                state(id, .validating); emitItem(id, .validating)
                var publicationTime = now
                if lifecycleJournal != nil {
                    try await persistLifecycle(owner, phase: .validating, bytes: reception.received, scope: .receiving)
                    publicationTime = try await lifecycleNow(owner, scope: .receiving)
                }
                let copy: LocalCopy
                if let policy = managedPolicy, let context = managedContext, let permit = managedPermit {
                    // Strict synchronous preparation can still be an ordinary
                    // content/storage failure. Acquire ownership only on success,
                    // still before the first critical await (no cancellation gap).
                    let material = try reception.prepareWindow(at: publicationTime)
                    managedOwner = owner; preparedObservation = material
                    // A local-only lookup token is retained even if prepare writes
                    // its receipt and then loses the acknowledgement. NEVER publish
                    // with this fallback; the actual returned plan is required below.
                    let reviewPlan = ManagedPublicationPlan(permit: permit, material: material, disposition: .publishNew)
                    managedPrepared[id] = ManagedPreparedRecord(context: context, permit: permit, plan: reviewPlan, material: material, reception: reception)
                    let plan = try await policy.prepare(context, permit: permit, material: material)
                    try publicationOwner(id, owner, permit)
                    guard plan.permitID == permit.id, plan.operationID == permit.operationID, plan.attemptID == owner, plan.materialID == material.identifier else { throw DownloadIssue.staleAttempt }
                    managedPlan = plan
                    managedPrepared[id] = ManagedPreparedRecord(context: context, permit: permit, plan: plan, material: material, reception: reception)
                    if publicationProbe != nil {
                        await observePublicationProbe(.prepared, .init(itemID: id, attemptID: owner, request: context.request, directory: directory.root, prepared: material))
                        try publicationOwner(id, owner, permit)
                    }
                    try await policy.validatePublication(context, permit: permit, plan: plan)
                    try publicationOwner(id, owner, permit)
                    if lifecycleJournal != nil {
                        try await persistLifecycle(owner, phase: .publishing, bytes: reception.received, scope: .publication)
                        publicationTime = try await lifecycleNow(owner, scope: .publication)
                        try publicationOwner(id, owner, permit)
                    }
                    do { copy = try reception.publishManaged(material, plan: plan, permit: permit, at: publicationTime).copy }
                    catch ManagedPublicationWriteFailure.physicalSaved(let physical) { copy = physical.copy; managedSyncFailed = true }
                    pendingCopy = copy
                    managedRecords[id] = ManagedRecord(context: context, permit: permit, plan: plan, material: material, reception: reception, copy: copy)
                } else if let publicationProbe {
                    guard let item = ledger.items.first(where: { $0.id == id }) else { throw DownloadIssue.stateUnknown }
                    let prepared = try reception.prepareWindow(at: publicationTime)
                    preparedObservation = prepared
                    if publicationProbe.experiment != nil { experimentalPublicationOwner = owner }
                    let context = DownloadPublicationProbeContext(itemID: id, attemptID: owner, request: item.request,
                                                                  directory: directory.root, prepared: prepared)
                    await observePublicationProbe(.prepared, context)
                    // Preserve old-attempt isolation across this new suspension.
                    // No durable-retention/cancel barrier is supplied by a probe.
                    guard owner == attempt, !ending, !terminalStarted else { return }
                    if lifecycleJournal != nil {
                        try await persistLifecycle(owner, phase: .publishing, bytes: reception.received, scope: .publication)
                        publicationTime = try await lifecycleNow(owner, scope: .publication)
                    }
                    copy = try reception.publishPrepared(prepared, at: publicationTime) { phase, _ in
                        publicationProbe.synchronous?(phase, context)
                    }
                } else if lifecycleJournal != nil {
                    let prepared = try reception.prepareWindow(at: publicationTime)
                    try await persistLifecycle(owner, phase: .publishing, bytes: reception.received, scope: .publication)
                    publicationTime = try await lifecycleNow(owner, scope: .publication)
                    copy = try reception.publishPrepared(prepared, at: publicationTime)
                } else { copy = try reception.finishWindow(at: now) }
                pendingCopy = copy
                await close(owner, report: DownloadReport(download: .saved(copy), retention: RetentionResult(status: .unknown)))
            }
        } catch { await fail(owner, issue: error as? DownloadIssue ?? .invalidTransfer) }
    }
    private func streamEnded(_ token: UUID) async {
        guard token == attempt, !ending, !terminalStarted else { return }
        await fail(token, issue: .missingCompletion)
    }
    private func streamFailed(_ token: UUID, error: any Error) async {
        guard token == attempt, !ending, !terminalStarted else { return }
        await fail(token, issue: error as? DownloadIssue ?? .invalidTransfer)
    }
    private func armTimer(_ token: UUID) {
        guard token == attempt, !ending, !terminalStarted else { return }
        timer?.cancel(); timer = nil
        guard let deadline = reception?.deadline else { return }
        let clock = self.clock
        timer = Task { [weak self] in
            do { try await clock.sleep(until: deadline); await self?.checkDeadline(for: token) } catch {}
        }
    }
    public func checkDeadline() async { if let token = attempt { await checkDeadline(for: token) } }
    private func checkDeadline(for token: UUID) async {
        guard token == attempt, !ending, !terminalStarted, let reception else { return }
        let now = await clock.elapsed()
        guard token == attempt, !ending, !terminalStarted else { return }
        do { try reception.checkTime(at: now) } catch { await fail(token, issue: error as? DownloadIssue ?? .stalled) }
    }
    private func fail(_ token: UUID, issue: DownloadIssue) async {
        guard token == attempt, !ending, !terminalStarted, let id = active else { return }
        if lifecycleJournal != nil { lifecycleTerminalIssue = issue.recorded }
        terminalStarted = true
        paused = true
        if managedOwner == token, let permit = managedPermit, managedRecords[id] == nil {
            managedResults[id] = .init(operationID: permit.operationID, attemptID: token, state: .pendingReview)
        }
        reception?.cancel()
        let report: DownloadReport
        if issue == .cancelled || cancellationRequested {
            try? ledger.cancel(id); emit(.state(id, .cancelled))
            report = DownloadReport(download: .cancelled, retention: RetentionResult(status: .unknown))
        } else {
            history[id, default: []].append(issue)
            state(id, .failed); emit(.issue(id, issue))
            let reason: DownloadFailure = issue == .storageFailure ? .storageFailure :
                ([.stalled, .completionTimeout, .sendUnconfirmed, .stateUnknown, .reselectRequired].contains(issue) ? .interrupted : .invalidContent)
            report = DownloadReport(download: .failed(reason), retention: RetentionResult(status: .unknown))
        }
        await publishProgress()
        await close(token, report: report)
    }
    private func close(_ token: UUID, report planned: DownloadReport) async {
        guard token == attempt, !ending, let id = active else { return }
        ending = true; starting = false; terminalStarted = true
        reader?.cancel(); reader = nil; timer?.cancel(); timer = nil
        if lifecycleJournal != nil, lifecycleWriting != nil {
            await withCheckedContinuation { lifecycleWriteWaiters.append($0) }
            guard active == id, attempt == token, ending else { return }
        }
        let source = self.source
        // Cleanup is an uncancelled barrier; no next request starts before it returns.
        if managedPolicy == nil || managedSourceTouched { await Task.detached { await source.end(attempt: token) }.value }
        guard active == id, attempt == token, ending else { return }
        if lifecycleJournal != nil, lifecycleSequence > 0, !lifecycleFailed, cancellationRequested {
            do { try await persistLifecycle(token, phase: .cancelRequested, bytes: reception?.received ?? lifecycleBytes, scope: .closing, issue: .cancelled) }
            catch { paused = true }
            guard active == id, attempt == token, ending else { return }
        }
        let report: DownloadReport
        if pendingCopy != nil {
            state(id, .saved)
            report = planned
        } else if ledger.items.first(where: { $0.id == id })?.state == .cancelled {
            report = DownloadReport(download: .cancelled, retention: RetentionResult(status: .unknown))
        } else { report = planned }
        if let publicationProbe, let item = ledger.items.first(where: { $0.id == id }) {
            let context = DownloadPublicationProbeContext(itemID: id, attemptID: token, request: item.request,
                directory: directory.root, prepared: preparedObservation, report: report)
            await observePublicationProbe(.beforeResult, context)
            guard active == id, attempt == token, ending else { return }
        }
        var finalReport = report
        if let policy = managedPolicy, let record = managedRecords[id], record.context.attemptID == token {
            var result = ManagedRegistrationAcknowledgement(operationID: record.permit.operationID, attemptID: token, state: .unknown)
            if lifecycleJournal != nil, lifecycleSequence > 0, !lifecycleFailed {
                do { try await persistLifecycle(token, phase: .commitUnknown, bytes: record.copy.byteCount, scope: .closing) }
                catch { paused = true }
                guard active == id, attempt == token, ending, managedOwner == token, managedPermit?.id == record.permit.id else { return }
                // A journal fault cannot turn an already published copy into
                // no-copy. Existing C2 commit/lookup below remains authoritative;
                // paused prevents any successor card request on that fault.
            }
            if !managedSyncFailed {
                do {
                    result = try await policy.commit(record.context, permit: record.permit, plan: record.plan, copy: record.copy)
                    guard active == id, attempt == token, managedOwner == token, managedPermit?.id == record.permit.id else { return }
                } catch {
                    guard active == id, attempt == token, managedOwner == token, managedPermit?.id == record.permit.id else { return }
                    if let found = try? await policy.lookup(record.context, permit: record.permit, plan: record.plan) { result = found }
                    guard active == id, attempt == token, managedOwner == token, managedPermit?.id == record.permit.id else { return }
                }
            } else {
                if let found = try? await policy.lookup(record.context, permit: record.permit, plan: record.plan) { result = found }
                guard active == id, attempt == token, managedOwner == token, managedPermit?.id == record.permit.id else { return }
            }
            guard active == id, attempt == token, managedOwner == token, managedPermit?.id == record.permit.id else { return }
            if result.operationID != record.permit.operationID || result.attemptID != token { result = .init(operationID: record.permit.operationID, attemptID: token, state: .unknown) }
            if result.permitsContinuation && !managedSyncFailed {
                do { try record.reception.finalizeManaged(record.material, plan: record.plan, permit: record.permit) }
                catch { result = .init(operationID: result.operationID, attemptID: token, state: result.state, recordingID: result.recordingID, copyID: result.copyID, requiresReview: true) }
            }
            if managedSyncFailed { result = .init(operationID: record.permit.operationID, attemptID: token, state: result.state, recordingID: result.recordingID, copyID: result.copyID, requiresReview: true) }
            managedResults[id] = result
            if result.permitsContinuation { managedRecords.removeValue(forKey: id); managedPrepared.removeValue(forKey: id) }
            if !result.permitsContinuation { paused = true }
            finalReport = DownloadReport(download: report.download, retention: report.retention, registration: result)
            record.permit.observe(.beforeCompletion)
        }
        if managedRecords[id] == nil, let pending = managedResults[id] {
            finalReport = DownloadReport(download: report.download, retention: report.retention, registration: pending)
        }
        if let context = managedContext, let lifecycle = managedPolicy as? any ManagedDownloadResourceReleasing {
            // close cancels its reader task before reaching this barrier. Run
            // mandatory cleanup outside that cancellation context (as source.end
            // above), so a cooperative adapter cannot return early on cancel.
            await Task.detached { await lifecycle.releaseResources(context) }.value
            guard active == id, attempt == token, ending else { return }
        }
        if pendingCopy == nil, cancellationRequested {
            // Cancellation can join while releaseResources is suspended. It may
            // settle an unpublished failure, but can never erase a saved copy.
            if ledger.items.first(where: { $0.id == id })?.state != .cancelled {
                try? ledger.cancel(id); emit(.state(id, .cancelled))
            }
            finalReport = DownloadReport(download: .cancelled, retention: finalReport.retention, registration: finalReport.registration)
        }
        if lifecycleJournal != nil, lifecycleSequence > 0, !lifecycleFailed {
            let acknowledgement = finalReport.registration
            let unknown = acknowledgement?.state == .unknown || acknowledgement?.state == .pendingReview
            // Unknown/review is a Queue projection, not proof of a C2 state.
            // Bind the operation, but let Store query C2 rather than assert a
            // fabricated registered/saved/cancelled outcome.
            let fact = unknown ? nil : acknowledgement
            do {
                try await persistLifecycle(token, phase: unknown ? .commitUnknown : .settled,
                    bytes: reception?.received ?? lifecycleBytes, scope: .closing, registration: fact,
                    issue: finalReport.download == .cancelled ? .cancelled : lifecycleTerminalIssue)
            } catch { paused = true }
            guard active == id, attempt == token, ending else { return }
        }
        let afterResultContext = ledger.items.first(where: { $0.id == id }).map {
            DownloadPublicationProbeContext(itemID: id, attemptID: token, request: $0.request,
                directory: directory.root, prepared: preparedObservation, report: finalReport)
        }
        if lifecycleJournal != nil, let epoch = lifecycleEpoch, let item = ledger.items.first(where: { $0.id == id }) {
            terminalRetryContexts[id] = .init(runtimeItemID: id, attemptID: token, processEpoch: epoch,
                journalSequence: lifecycleSequence, operationID: managedPermit?.operationID ?? lifecycleOperation,
                c2Began: lifecycleC2Began, preparedComplete: managedPrepared[id] != nil || preparedObservation != nil,
                physicalSaved: pendingCopy != nil || managedRecords[id] != nil,
                receivedBytes: reception?.received ?? lifecycleBytes, targetBytes: item.request.entry.byteCount,
                journalConfirmed: !lifecycleFailed && lifecycleWriting == nil && lifecycleSequence > 0)
        }
        publishReport(id, finalReport)
        managedPermit?.observe(.completionAfter)
        // No mandatory cleanup suspension is allowed between completion and
        // retiring this owner. Post-result diagnostics run only after retirement.
        reception = nil; pendingCopy = nil; preparedObservation = nil; experimentalPublicationOwner = nil
        managedOwner = nil; managedContext = nil; managedPermit = nil; managedPlan = nil; managedSyncFailed = false; managedSourceTouched = false
        active = nil; attempt = nil; ending = false; cancellationRequested = false; terminalStarted = false
        let waiters = closeWaiters; closeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if publicationProbe != nil, let afterResultContext {
            await observePublicationProbe(.afterResult, afterResultContext)
            // Nothing below clears an owner: a reentrant caller may already
            // have explicitly started another attempt while diagnostics waited.
        }
        await publishProgress()
        if let publicationProbe, let item = ledger.items.first(where: { $0.id == id }) {
            await observePublicationProbe(.queueSettled, .init(itemID: id, attemptID: token, request: item.request,
                directory: directory.root, report: finalReport, automaticContinuationPlanned: !paused && !selectionsInvalid))
        }
        if !paused, !selectionsInvalid { Task { await self.advance() } }
    }
    public func retry(_ id: UUID) async throws {
        guard !retiredRetryItems.contains(id) else { throw DownloadIssue.staleAttempt }
        let lease = try reserveControl(id, state: .failed, idle: true, reviewed: true)
        defer { releaseControl(lease) }
        let result = try await verificationResult(lease.request)
        try validateControl(lease, state: .failed)
        try acceptVerification(result)
        if managedReviewed.remove(id) != nil {
            managedResults.removeValue(forKey: id); managedPrepared.removeValue(forKey: id)
        }
        try ledger.retry(id); reports.removeValue(forKey: id)
        let waiting = ledger.items.filter { $0.state == .waiting }.map(\.id)
        try ledger.reorderWaiting([id] + waiting.filter { $0 != id })
        paused = false; state(id, .waiting)
        await publishProgress()
        try validateControl(lease, state: .waiting)
        await advance(owning: lease.id)
    }
    public func skip(_ id: UUID) async throws {
        guard !retiredRetryItems.contains(id) else { throw DownloadIssue.staleAttempt }
        let lease = try reserveControl(id, state: .failed, idle: true, reviewed: true)
        defer { releaseControl(lease) }
        let result = try await verificationResult(lease.request)
        try validateControl(lease, state: .failed)
        try acceptVerification(result)
        if managedReviewed.remove(id) != nil {
            managedResults.removeValue(forKey: id); managedPrepared.removeValue(forKey: id)
        }
        try ledger.skip(id); emit(.state(id, .skipped)); paused = false
        if let previous = reports[id] { publishReport(id, previous) }
        await publishProgress()
        try validateControl(lease, state: .skipped)
        await advance(owning: lease.id)
    }
    public func reorderWaiting(_ ids: [UUID]) throws {
        guard control == nil else { throw DownloadIssue.busy }
        try ledger.reorderWaiting(ids)
    }
    public func cancelItem(_ id: UUID) async { await cancelItem(id, owning: nil) }
    private func cancelItem(_ id: UUID, owning lease: UUID?) async {
        guard !retiredRetryItems.contains(id) else { return }
        guard let item = ledger.items.first(where: { $0.id == id }) else { return }
        let experimentOwns = publicationProbe?.experiment != nil && active == id && attempt != nil && experimentalPublicationOwner == attempt
        let managedOwns = managedPolicy != nil && active == id && attempt != nil && managedOwner == attempt
        guard item.state != .saved || experimentOwns || managedOwns else { return }
        if active == id {
            if lease == nil || control?.id != lease { controlEpoch = UUID() }
            paused = true
            if let attempt {
                publicationProbe?.synchronous?(.cancellationObserved, .init(itemID: id, attemptID: attempt, request: item.request,
                    directory: directory.root, prepared: preparedObservation))
            }
            if let attempt, managedOwns || (experimentalPublicationOwner == attempt && publicationProbe?.experiment != nil) {
                // Actual in-Queue prototype barrier: cancellation joins the
                // owner; it cannot cancel/discard the prepared file or reader.
                cancellationRequested = true
                await withCheckedContinuation { closeWaiters.append($0) }
                return
            }
            if pendingCopy == nil { cancellationRequested = true; reception?.cancel(); try? ledger.cancel(id); emit(.state(id, .cancelled)) }
            if starting || ending || terminalStarted { await withCheckedContinuation { closeWaiters.append($0) }; return }
            if let token = attempt { await fail(token, issue: .cancelled) }
        } else {
            guard item.state == .waiting || item.state == .failed else { return }
            if lease == nil || control?.id != lease { controlEpoch = UUID() }
            try? ledger.cancel(id); emit(.state(id, .cancelled)); cancelledReport(id)
            settleCancelledManagedReview(id)
            await publishProgress()
        }
    }
    public func cancel() async { await cancelRemaining() }
    public func cancelRemaining() async {
        controlEpoch = UUID()
        paused = true
        for item in ledger.items where item.id != active && (item.state == .waiting || item.state == .failed) {
            try? ledger.cancel(item.id); emit(.state(item.id, .cancelled)); cancelledReport(item.id)
            settleCancelledManagedReview(item.id)
        }
        if let id = active { await cancelItem(id) }
        await publishProgress()
    }
    public func switchImmediately(to id: UUID, confirmed: Bool) async throws -> Bool {
        guard confirmed else { return false } // disclose cancellation/from-zero cost first
        guard ledger.snapshot.unresolvedFailures == 0 else { throw DownloadIssue.busy }
        let lease = try reserveControl(id, state: .waiting, idle: false)
        defer { releaseControl(lease) }
        let result = try await verificationResult(lease.request)
        try validateControl(lease, state: .waiting)
        try acceptVerification(result)
        // A valid target and confirmed context precede every destructive interruption.
        paused = true
        if let current = active { await cancelItem(current, owning: lease.id) }
        try validateControl(lease, state: .waiting, afterClosing: true)
        let waiting = ledger.items.filter { $0.state == .waiting }.map(\.id)
        try ledger.reorderWaiting([id] + waiting.filter { $0 != id })
        paused = false
        await advance(owning: lease.id)
        return true
    }
    public func updateRetention(for id: UUID, result: RetentionResult) throws {
        guard let old = reports[id], case .saved = old.download else { throw DownloadIssue.stateUnknown }
        var observations = old.retention.observations
        for observation in result.observations where !observations.contains(observation) { observations.append(observation) }
        let updated = DownloadReport(download: old.download, retention: RetentionResult(status: result.status, observations: observations), registration: old.registration)
        reports[id] = updated; emit(.report(id, updated))
        if result.status != .present { controlEpoch = UUID(); paused = true }
    }
    private func publishProgress() async {
        progressDirty = true
        let now = await clock.elapsed()
        if let previous = lastProgress, now - previous < timing.progressInterval {
            if flush == nil {
                let clock = self.clock, deadline = previous + timing.progressInterval
                flush = Task { [weak self] in
                    do { try await clock.sleep(until: deadline); await self?.flushProgress() } catch {}
                }
            }
        } else {
            lastProgress = now; progressDirty = false
            emit(.progress(snapshot(), at: now))
        }
    }
    private func flushProgress() async { flush = nil; if progressDirty { await publishProgress() } }
    public func shutdown() async {
        await cancelRemaining()
        reader?.cancel(); timer?.cancel(); flush?.cancel(); flush = nil
        for observer in observers.values { observer.finish() }; observers.removeAll()
        for (id, observers) in itemObservers {
            if let report = reports[id] { for observer in observers.values { observer.yield(.finished(report)); observer.finish() } }
            else { for observer in observers.values { observer.finish(throwing: DownloadIssue.stateUnknown) } }
        }
        itemObservers.removeAll()
        // Receipt-owned complete files survive ARC teardown; only capabilities
        // and reception buffers are released. No directory scanning/deletion.
        managedRecords.removeAll(); managedPrepared.removeAll(); managedReviewed.removeAll()
        if lifecycleJournal != nil { try? await sealLifecycle(owningReview: nil) }
    }
}
