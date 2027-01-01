import Foundation
@_spi(CardAccess) import KoeSession
import KoeTransport
@_spi(CardAccess) import KoeDownload

// Batches, audits and timing reports around KoeKit's card access. Connections, keys,
// lists and download grants belong to `access`; this actor only follows its results.
public actor ProbeRuntime: ProbeNativeConnectionDiagnosing, ProbeListComparing {
    public let sessions: SessionCoordinator
    public let listing: RecordingListing
    private let access: BluetoothCardAccess
    private let timingClock: any DownloadClock
    private let preparationTimings: ProbeTimingRecorder
    private var discoveryOperation: UUID?
    private var connectOperations: [UUID: [UUID]] = [:]
    private var connectionTimingOperation: UUID?
    private var mostRecentTimingCard: UUID?
    private var preparationSelection: (generation: UUID, operations: Set<UUID>)?
    private var batchPreparationOperations: Set<UUID> = []
    private var knownCardIDs: Set<UUID> = []
    // The grant this runtime made. Set only after `access` accepted it and cleared
    // before `access` is asked to end it.
    private var nativeAuthorization: ProbeNativeDownloadAuthorization?
    private var comparing = false // a list comparison and a download exclude each other
    // `access` may already hold a grant that is not in `nativeAuthorization` yet.
    private var authorizing = false
    // Test seam: nil keeps the production path unchanged.
    private var nativeSourceMade: (@Sendable () async -> Void)?
    func setNativeSourceMadeForTesting(_ action: @escaping @Sendable () async -> Void) { nativeSourceMade = action }
    private var nativeBatch: ProbeBatchCoordinator?
    private var nativeBatchCancellation: Task<Void, Never>?
    private var nativeRecoveryOperation: UUID?
    private var nativeControlRevision: UInt64 = 0
    // Internal test seam for the existing cross-actor snapshot read. Nil keeps
    // the production path unchanged; tests delay real reads, not fabricate state.
    private var nativeSnapshotReader: (@Sendable (ProbeBatchCoordinator) async -> ProbeBatchSnapshot)?
    func setNativeSnapshotReaderForTesting(_ reader: @escaping @Sendable (ProbeBatchCoordinator) async -> ProbeBatchSnapshot) {
        nativeSnapshotReader = reader
    }
    private var nativeLastBatchSnapshot: ProbeBatchSnapshot?
    private var nativeBatchWorking = false
    private var nativeWorkWaiters: [CheckedContinuation<Void, Never>] = []
    private var nativeTimings: ProbeTimingRecorder?
    private var nativeTimingScope: ProbeTimingScope = .batch
    public init(radio: any BluetoothRadio, clock: any DownloadClock = ProbeMonotonicTimingClock()) throws {
        try self.init(radio: radio, credentials: ProbeCredentials(), clock: clock)
    }
    init(radio: any BluetoothRadio, credentials: ProbeCredentials, clock: any DownloadClock = ProbeMonotonicTimingClock()) throws {
        let access = try BluetoothCardAccess(radio: ProbeComparisonRadio(radio: radio), credentials: credentials)
        self.access = access; sessions = access.sessions; listing = access.listing
        timingClock = clock; preparationTimings = ProbeTimingRecorder(clock: clock)
    }
    public func discover() async throws -> [AdvertisedCard] {
        guard nativeAuthorization == nil, !nativeBatchWorking, !comparing else { throw ConnectionIssue.busy }
        let operation = UUID()
        let timing = ProbeAccessTiming(recorder: preparationTimings, scope: .attempt(operation)) { [weak self] in
            await self?.discoveryAccepted(operation)
        }
        let cards = try await access.discover(observer: timing)
        knownCardIDs = Set(cards.map(\.id))
        return cards
    }
    // A refused discovery must not discard the previous connection's timings.
    private func discoveryAccepted(_ operation: UUID) {
        discoveryOperation = operation
        connectOperations.removeAll(); mostRecentTimingCard = nil; preparationSelection = nil; batchPreparationOperations.removeAll()
        knownCardIDs.removeAll(); nativeTimings = nil; nativeLastBatchSnapshot = nil; nativeBatch = nil
    }
    public func connect(_ id: UUID, device: String, transport: String) async throws {
        guard !comparing else { throw ConnectionIssue.busy }
        let operation = UUID(), revision = nativeControlRevision
        let timing = ProbeAccessTiming(recorder: preparationTimings, scope: .attempt(operation)) { [weak self] in
            await self?.connectionAccepted(operation, card: id)
        }
        do {
            let connected = try await access.connect(id, device: device, transport: transport, observer: timing)
            guard nativeControlRevision == revision else { return } // a later disconnect already ended it
            var operations = Set(connectOperations[id] ?? [])
            if let discoveryOperation { operations.insert(discoveryOperation) }
            preparationSelection = (connected.generation, operations)
        } catch {
            if connectionTimingOperation == operation { preparationSelection = nil }
            throw error
        }
    }
    private func connectionAccepted(_ operation: UUID, card: UUID) {
        connectionTimingOperation = operation
        if knownCardIDs.contains(card) { mostRecentTimingCard = card; connectOperations[card, default: []].append(operation) }
    }
    public func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic? {
        guard !Task.isCancelled, let authorization = nativeAuthorization?.id, nativeBatchCancellation == nil else { return nil }
        let revision = nativeControlRevision
        let value = await access.connectionDiagnostic()
        guard !Task.isCancelled, nativeControlRevision == revision,
              nativeAuthorization?.id == authorization,
              nativeBatchCancellation == nil else { return nil }
        return value
    }
    public func readFailureDiagnostic() async -> ProbeReadFailureDiagnostic? { await access.readFailure() }
    public func refresh() async throws -> ListingReadResult {
        guard !comparing else { throw ConnectionIssue.busy }
        let scope = connectionTimingOperation.map(ProbeTimingScope.attempt) ?? .batch
        let began = await preparationTimings.now()
        do {
            let value = try await access.refresh()
            try? await preparationTimings.record(.init(scope: scope, phase: .listRead, began: began, ended: await preparationTimings.now(), succeeded: value.isDownloadReady))
            return value
        } catch {
            try? await preparationTimings.record(.init(scope: scope, phase: .listRead, began: began, ended: await preparationTimings.now(), succeeded: false))
            throw error
        }
    }
    public func compareListing(progress: @escaping @Sendable (ProbeListProgress) async -> Void) async throws -> ProbeListComparison {
        guard !comparing, !authorizing, !nativeBatchWorking, nativeBatchCancellation == nil, nativeAuthorization == nil, nativeRecoveryOperation == nil else { throw ConnectionIssue.busy }
        comparing = true; defer { comparing = false }
        let value = await comparedLists(progress: progress)
        // No list of a comparison, whatever its conclusion, and no list read before it may
        // authorize a download. That needs a new read.
        await listing.invalidate()
        return value
    }
    private func comparedLists(progress: @escaping @Sendable (ProbeListProgress) async -> Void) async -> ProbeListComparison {
        guard let session = try? await sessions.currentSession() else {
            return ProbeListComparison(outcome: .incomplete(.sessionEnded), full: nil, early: nil)
        }
        let first = await comparedRead(.fullWindows, session: session, progress: progress)
        let full: ListSnapshot
        switch first.list {
        case .success(let value): full = value
        case .failure(let reason): return ProbeListComparison(outcome: .incomplete(reason), full: first.numbers, early: nil)
        }
        let second = await comparedRead(.earlyEnd, session: session, progress: progress)
        switch second.list {
        case .success(let early):
            return ProbeListComparison(outcome: ProbeListComparison.outcome(full: full, early: early), full: first.numbers, early: second.numbers)
        case .failure(let reason):
            return ProbeListComparison(outcome: .incomplete(reason), full: first.numbers, early: second.numbers)
        }
    }
    private func comparedRead(_ rule: ProbeListRule, session: SessionContext, progress: @escaping @Sendable (ProbeListProgress) async -> Void)
        async -> (list: Result<ListSnapshot, ProbeListComparison.Reason>, numbers: ProbeListPassNumbers) {
        let pass = ProbeListPass(rule: rule, clock: timingClock, began: await timingClock.elapsed(), progress: progress)
        let access = self.access
        let result = try? await ProbeListPass.$current.withValue(pass) { try await access.refresh() }
        let numbers = await pass.result()
        let current = (try? await sessions.verify(session)) != nil
        // Every doubt ends here as "not complete"; only two whole, current lists are compared.
        if Task.isCancelled { return (.failure(.cancelled), numbers) }
        guard let result else { return (.failure(current ? .readFailed : .sessionEnded), numbers) }
        switch result.failure {
        case nil: break
        case .countChanged: return (.failure(.listChanged), numbers)
        case .transportFailure, .sessionChanged, .invalidated: return (.failure(.sessionEnded), numbers)
        default: return (.failure(.readFailed), numbers)
        }
        guard current, result.snapshot.session == session else { return (.failure(.sessionEnded), numbers) }
        guard result.isDownloadReady, let count = result.snapshot.independentCount else { return (.failure(.readFailed), numbers) }
        guard numbers.followedRule(count: count) else { return (.failure(.ruleNotFollowed), numbers) }
        return (.success(result.snapshot), numbers)
    }
    public func disconnect() async {
        nativeControlRevision &+= 1; nativeRecoveryOperation = nil
        nativeAuthorization = nil; preparationSelection = nil
        await access.disconnect()
    }
    public func makeNativeDownloadSource(_ authorization: ProbeNativeDownloadAuthorization) async throws -> ProbeNativeDownloadSource {
        guard !comparing, !authorizing, nativeAuthorization == nil, nativeRecoveryOperation == nil else { throw ProbeNativeDownloadFailure.busy }
        authorizing = true; defer { authorizing = false }
        let revision = nativeControlRevision
        let timing = nativeTimings.map { ProbeAccessTiming(recorder: $0, scope: .batch) }
        let source = try await access.makeDownloadSource(authorization, observer: timing)
        await nativeSourceMade?()
        // A disconnect that arrived meanwhile has ended, or is about to end, this grant.
        guard nativeControlRevision == revision else { throw ProbeNativeDownloadFailure.revoked }
        nativeAuthorization = authorization
        try Task.checkCancellation()
        return ProbeNativeDownloadSource(source: source, timing: timing)
    }
    func acquireNativeDownload(_ authorization: ProbeNativeDownloadAuthorization) async throws -> CardDownloadLease {
        try await access.acquire(authorization, attempt: nil, observer: nativeAuditTiming())
    }
    func releaseNativeDownload(_ authorization: ProbeNativeDownloadAuthorization, generation: UUID) async {
        await access.release(authorization, generation: generation)
    }
    private func nativeAuditTiming() -> ProbeAccessTiming? {
        nativeTimings.map { ProbeAccessTiming(recorder: $0, scope: nativeTimingScope) }
    }
    public func snapshot() async throws -> ListSnapshot {
        guard !comparing else { throw ConnectionIssue.busy }
        do { return try await access.snapshot(observer: nativeAuditTiming()) }
        catch ProbeNativeDownloadFailure.identityChanged { throw ProbeBatchIssue.identityChanged }
    }
    public func reconnectAndSnapshot() async throws -> ListSnapshot {
        // Every native audit request already acquires/authenticates/closes a fresh
        // physical epoch. A separate call necessarily performs another reconnect.
        try await snapshot()
    }

    public func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                              update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        guard !comparing, !nativeBatchWorking, nativeBatchCancellation == nil, nativeAuthorization == nil, nativeRecoveryOperation == nil else { throw ProbeNativeDownloadFailure.busy }
        nativeBatchWorking = true; defer { finishNativeWork() }
        nativeLastBatchSnapshot = nil
        do {
            let clock = timingClock
            // All phase timestamps must share one origin.
            let recorder = ProbeTimingRecorder(clock: clock)
            nativeTimings = recorder
            let source = try await makeNativeDownloadSource(authorization)
            batchPreparationOperations = preparationSelection?.generation == authorization.snapshot.session.generation ? preparationSelection!.operations : []
            let batch = ProbeBatchCoordinator(source: source, auditor: self, directory: try DownloadDirectory(root: authorization.outputDirectory), clock: clock, timings: recorder)
            nativeBatch = batch
            let requests = authorization.targets.map { DownloadRequest(session: authorization.snapshot.session, entry: $0, candidate: .none) }
            return try await monitorNativeBatch(batch, update: update) { try await batch.start(requests: requests, baseline: authorization.snapshot) }
        } catch {
            if nativeAuthorization?.id == authorization.id { await disconnect() }
            throw error
        }
    }
    public func controlNativeBatch(_ action: ProbeNativeDownloadAction,
                                  update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        guard !nativeBatchWorking, nativeBatchCancellation == nil, nativeRecoveryOperation == nil, let batch = nativeBatch, nativeAuthorization != nil else { throw ProbeNativeDownloadFailure.busy }
        nativeControlRevision &+= 1
        nativeBatchWorking = true; defer { finishNativeWork() }
        return try await monitorNativeBatch(batch, update: update) {
            switch action {
            case .retry: try await batch.retryCurrentDownload()
            case .skip: try await batch.skipFailedAndContinue()
            case .recheck(let id): try await batch.recheckRetention(for: id)
            case .resume: try await batch.resumeAfterAudit()
            }
        }
    }
    public func cancelCurrentNativeDownload(update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        try await recoverNativeBatch(waitForSettlement: true, update: update) { batch in try await batch.cancelCurrentDownload() }
    }
    public func switchNativeDownload(to id: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        guard confirmed else { throw ProbeBatchIssue.invalidSelection }
        return try await recoverNativeBatch(waitForSettlement: false, update: update) { batch in
            guard try await batch.switchImmediately(to: id, confirmed: true) else { throw ProbeBatchIssue.invalidSelection }
        }
    }
    public func switchNativeDownload(to id: UUID, expectedCurrent: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        guard confirmed else { throw ProbeBatchIssue.invalidSelection }
        return try await recoverNativeBatch(waitForSettlement: false, update: update) { batch in
            guard try await batch.switchImmediately(to: id, expectedCurrent: expectedCurrent, confirmed: true) else { throw ProbeBatchIssue.invalidSelection }
        }
    }
    private func recoverNativeBatch(waitForSettlement: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void,
                                    action: @escaping @Sendable (ProbeBatchCoordinator) async throws -> Void) async throws -> ProbeBatchSnapshot {
        guard nativeRecoveryOperation == nil, nativeBatchCancellation == nil,
              let batch = nativeBatch, let authorization = nativeAuthorization?.id else { throw ProbeBatchIssue.busy }
        let operation = UUID()
        nativeRecoveryOperation = operation; nativeControlRevision &+= 1
        defer { if nativeRecoveryOperation == operation { nativeRecoveryOperation = nil } }
        // The running batch already owns an observer. Refused validation must
        // not wait for or interrupt its otherwise unchanged transfer.
        try await action(batch)
        try validateNativeRecovery(operation, authorization: authorization, batch: batch)
        if waitForSettlement {
            await batch.waitUntilSettled()
            try validateNativeRecovery(operation, authorization: authorization, batch: batch)
            await waitForNativeWork(owning: operation)
            try validateNativeRecovery(operation, authorization: authorization, batch: batch)
        }
        // A successful switch has already drained its captured old worker and
        // launched the target. Keep the original monitor/observer alive; this
        // control owns only its handoff, not the replacement worker's lifetime.
        let result = await batch.snapshot()
        try validateNativeRecovery(operation, authorization: authorization, batch: batch)
        await update(.progress(result))
        try validateNativeRecovery(operation, authorization: authorization, batch: batch)
        return result
    }
    private func finishNativeWork() {
        nativeBatchWorking = false
        let waiting = nativeWorkWaiters; nativeWorkWaiters = []
        for waiter in waiting { waiter.resume() }
    }
    private func waitForNativeWork(owning operation: UUID) async {
        while nativeBatchWorking, nativeRecoveryOperation == operation {
            await withCheckedContinuation { nativeWorkWaiters.append($0) }
        }
    }
    private func validateNativeRecovery(_ operation: UUID, authorization: UUID, batch: ProbeBatchCoordinator) throws {
        guard !Task.isCancelled, nativeRecoveryOperation == operation,
              nativeBatchCancellation == nil else { throw ProbeBatchIssue.cancelled }
        if let active = nativeBatch, active !== batch { throw ProbeBatchIssue.cancelled }
        if let current = nativeAuthorization, current.id != authorization { throw ProbeBatchIssue.cancelled }
    }
    private func monitorNativeBatch(_ batch: ProbeBatchCoordinator,
                                    update: @escaping @Sendable (ProbeBatchEvent) async -> Void,
                                    action: @escaping @Sendable () async throws -> Void) async throws -> ProbeBatchSnapshot {
        let stream = await batch.updates()
        let observer = Task {
            for await event in stream {
                await update(event)
                if case .progress(let value) = event, value.endedAt != nil { return }
            }
        }
        var actionError: (any Error)?
        do { try await action(); await batch.waitUntilSettled() }
        catch { actionError = error }
        // The update callback can itself suspend. Cancellation may finish while
        // it drains, so a snapshot captured before this join is not authoritative.
        observer.cancel(); await observer.value
        while true {
            // Cancellation owns disconnect as well as coordinator settlement.
            if let cancellation = nativeBatchCancellation { await cancellation.value }
            let ownedBeforeRead = nativeBatch === batch
            await batch.waitUntilSettled()
            let value: ProbeBatchSnapshot
            if let nativeSnapshotReader { value = await nativeSnapshotReader(batch) }
            else { value = await batch.snapshot() }
            // Either await above may let a cancellation start, or finish and
            // retire this owner. In both cases discard the in-flight value.
            if nativeBatchCancellation != nil { continue }
            if ownedBeforeRead, nativeBatch !== batch { continue }
            if let actionError, value.state != .cancelled { throw actionError }
            // An already retired owner was settled before this iteration began;
            // its fresh snapshot may be returned, never cached over a new owner.
            guard nativeBatch === batch else { return value }
            // No suspension between the final cancellation/ownership decision
            // and committing the snapshot and ownership transition.
            nativeLastBatchSnapshot = value
            switch value.state {
            case .completed, .partial, .cancelled:
                let finished = nativeAuthorization?.id
                nativeAuthorization = nil; nativeBatch = nil
                if let finished { await access.finishDownloads(for: finished) }
            default: break
            }
            return value
        }
    }
    public func cancelNativeBatch() async {
        if let cancellation = nativeBatchCancellation { await cancellation.value; return }
        let batch = nativeBatch
        let cancellation = Task {
            await self.finishNativeBatchCancellation(batch)
            // The task retires its own barrier before completing. Awaiters must
            // not clear a newer cancellation that started after their join.
            self.nativeBatchCancellation = nil
        }
        nativeBatchCancellation = cancellation
        await cancellation.value
    }
    private func finishNativeBatchCancellation(_ batch: ProbeBatchCoordinator?) async {
        if let batch {
            await batch.cancel()
            await batch.waitUntilSettled()
            let value = await batch.snapshot()
            // A monitor may already have retired this owner. Cleanup still owes
            // disconnect, but must not touch a genuinely different active batch.
            if let active = nativeBatch, active !== batch { return }
            nativeLastBatchSnapshot = value
        }
        await disconnect()
        if nativeBatch === batch { nativeBatch = nil }
    }

    public func useTimingScope(_ scope: ProbeTimingScope) { nativeTimingScope = scope }
    private func currentPreparationOperations() -> Set<UUID> {
        if let preparationSelection { return preparationSelection.operations }
        var operations = Set(mostRecentTimingCard.flatMap { connectOperations[$0] } ?? [])
        if let discoveryOperation { operations.insert(discoveryOperation) }
        return operations
    }
    private func preparationIntervals(_ operations: Set<UUID>) async -> [ProbeTimingInterval] {
        await preparationTimings.records().compactMap { value in
            guard case .attempt(let operation) = value.scope, operations.contains(operation) else { return nil }
            return ProbeTimingInterval(id: value.id, scope: .batch, phase: value.phase, began: value.began, ended: value.ended,
                succeeded: value.succeeded, observation: value.observation, requestBoundary: value.requestBoundary)
        }
    }
    public func nativeTimingIntervals() async -> [ProbeTimingInterval] {
        let recorder = nativeTimings
        let operations = recorder != nil ? batchPreparationOperations : currentPreparationOperations()
        let native = await recorder?.records() ?? [], preparation = await preparationIntervals(operations)
        return (native + preparation).sorted { $0.began == $1.began ? $0.ended < $1.ended : $0.began < $1.began }
    }
    public func nativeTransferTimings() async -> [ProbeTransferTiming] { await nativeTimings?.transferRecords() ?? [] }
    // Capture the recorder/batch pair before awaiting: a later batch must not
    // mix its raw stages with a previous batch's wall snapshot.
    public func nativeTimingReport() async -> ProbeTimingReport {
        let recorder = nativeTimings, active = nativeBatch, last = nativeLastBatchSnapshot
        let operations = recorder != nil ? batchPreparationOperations : currentPreparationOperations()
        let native = await recorder?.records() ?? [], preparation = await preparationIntervals(operations)
        let intervals = native + preparation, transfers = await recorder?.transferRecords() ?? []
        let associations = await recorder?.attempts() ?? [:]
        let value = await active?.snapshot() ?? last
        return ProbeTimingReport(intervals: intervals, transfers: transfers, snapshot: value, attemptItems: associations)
    }

}
