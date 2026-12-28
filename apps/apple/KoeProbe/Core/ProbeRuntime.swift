import Foundation
import KoeSession
import KoeTransport
import KoeDownload

public actor ProbeRuntime: ProbeNativeConnectionDiagnosing {
    public let sessions: SessionCoordinator
    public let listing: RecordingListing
    private let readFailures: ProbeReadFailureCollector
    private let credentials: ProbeCredentials
    private let radio: any BluetoothRadio
    private let timingClock: any DownloadClock
    private let preparationTimings: ProbeTimingRecorder
    private let preparationAdapter: ProbeConnectionAdapter
    private var discovering = false
    private var discoveryOperation: UUID?
    private var connectOperations: [UUID: [UUID]] = [:]
    private var connectionTimingOperation: UUID?
    private var mostRecentTimingCard: UUID?
    private var preparationSelection: (generation: UUID, operations: Set<UUID>)?
    private var batchPreparationOperations: Set<UUID> = []
    private var knownCards: [UUID: AdvertisedCard] = [:]
    private var selectedNativeCard: AdvertisedCard?
    private var nativeContext: ProbeNativeDownloadContext?
    private var nativeOperation: UUID?
    private struct NativeConnectionAttempt: Equatable {
        let authorization: UUID
        let operation: UUID
        let generation: UUID
    }
    private var nativeConnectionAttempt: NativeConnectionAttempt?
    private var nativePhysical: (any BluetoothConnection)?
    private var nativeOpening: Task<ProbeNativeDownloadLease, any Error>?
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
    private var nativeLogicalDrained = false
    private var nativeTimings: ProbeTimingRecorder?
    private var nativeTimingScope: ProbeTimingScope = .batch
    private var observation: Task<Void, Never>?
    private var observing = false
    private var connecting = false
    private var connectIntent: UUID?
    private var cleanupCount = 0
    private var pendingTerminalCheck = false
    public init(radio: any BluetoothRadio, credentials: ProbeCredentials = ProbeCredentials(), clock: any DownloadClock = ProbeMonotonicTimingClock()) throws {
        let preparation = ProbeTimingRecorder(clock: clock)
        let readFailures = ProbeReadFailureCollector()
        let adapter = ProbeConnectionAdapter(radio: radio, credentials: credentials, timings: preparation, readFailures: readFailures)
        let sessions = try SessionCoordinator(adapter: adapter)
        self.readFailures = readFailures; self.credentials = credentials; self.sessions = sessions; self.radio = radio; self.timingClock = clock; self.preparationTimings = preparation; self.preparationAdapter = adapter
        // A page includes a fresh 30s connection guard, 10s authentication guard
        // and a 3s full response window. This is a fault guard, NOT a longer scan.
        listing = RecordingListing(sessions: sessions, adapter: ProbeListingAdapter(sessions: sessions, connections: adapter),
                                   configuration: ListingConfiguration(responseTimeout: .seconds(60)))
    }
    deinit { observation?.cancel() }
    private func observeSession() async {
        guard !observing else { return }; observing = true
        let stream = await sessions.states()
        observation = Task { [weak self] in
            for await state in stream {
                if Task.isCancelled { break }
                switch state {
                case .failed, .disconnected: await self?.clearEndedCredentials()
                default: break
                }
            }
        }
    }
    private func clearEndedCredentials() async {
        if nativeContext != nil { return } // explicitly authorized in-memory batch owns its keys
        if connecting { pendingTerminalCheck = true; return }
        guard cleanupCount == 0 else { return }
        cleanupCount += 1; defer { cleanupCount -= 1 }
        // A buffered failure from an old connection must not clear a new ready
        // session. No new installation can start while this check/clear awaits.
        switch await sessions.status() {
        case .failed, .disconnected: await credentials.clear()
        default: break
        }
    }
    public func discover() async throws -> [AdvertisedCard] {
        guard nativeContext == nil, !nativeBatchWorking, !connecting, !discovering, cleanupCount == 0 else { throw ConnectionIssue.busy }
        readFailures.reset()
        discovering = true; defer { discovering = false }
        if (try? await sessions.currentSession()) != nil { throw ConnectionIssue.busy }
        let operation = UUID(); discoveryOperation = operation
        connectOperations.removeAll(); mostRecentTimingCard = nil; preparationSelection = nil; batchPreparationOperations.removeAll()
        knownCards.removeAll(); nativeTimings = nil; nativeLastBatchSnapshot = nil; nativeBatch = nil
        await preparationAdapter.usePreparationScope(operation)
        await observeSession()
        let cards = try await sessions.discover()
        knownCards = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        return cards
    }
    public func connect(_ id: UUID, device: String, transport: String) async throws {
        guard !connecting, !discovering, cleanupCount == 0, nativeContext == nil else { throw ConnectionIssue.busy }
        readFailures.reset()
        let intent = UUID(); connectIntent = intent; connecting = true; connectionTimingOperation = intent
        if knownCards[id] != nil { mostRecentTimingCard = id; connectOperations[id, default: []].append(intent) }
        await preparationAdapter.usePreparationScope(intent)
        defer {
            if connectIntent == intent { connectIntent = nil }
            connecting = false
            if pendingTerminalCheck {
                pendingTerminalCheck = false
                Task { await self.clearEndedCredentials() }
            }
        }
        do {
            await observeSession()
            try Task.checkCancellation()
            try await credentials.install(device: device, transport: transport)
            try Task.checkCancellation()
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            let connected = try await sessions.connect(to: id, keys: credentials.keys())
            await preparationAdapter.finishAuthentication(generation: connected.generation, succeeded: true)
            try Task.checkCancellation()
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            try await sessions.verify(connected)
            selectedNativeCard = knownCards[id]
            var operations = Set(connectOperations[id] ?? [])
            if let discoveryOperation { operations.insert(discoveryOperation) }
            preparationSelection = (connected.generation, operations)
        } catch { selectedNativeCard = nil; preparationSelection = nil; await credentials.clear(); throw error }
    }
    public func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic? {
        guard !Task.isCancelled, let owned = nativeConnectionAttempt,
              nativeContext?.authorization.id == owned.authorization,
              nativeBatchCancellation == nil else { return nil }
        let revision = nativeControlRevision
        let value = await radio.connectionDiagnostic(for: owned.generation)
        guard !Task.isCancelled, nativeConnectionAttempt == owned,
              nativeControlRevision == revision,
              nativeContext?.authorization.id == owned.authorization,
              nativeBatchCancellation == nil else { return nil }
        return value
    }
    public func readFailureDiagnostic() async -> ProbeReadFailureDiagnostic? { readFailures.snapshot() }
    public func refresh() async throws -> ListingReadResult {
        readFailures.reset()
        let scope = connectionTimingOperation.map(ProbeTimingScope.attempt) ?? .batch
        let began = await preparationTimings.now()
        do {
            let value = try await listing.refresh()
            try? await preparationTimings.record(.init(scope: scope, phase: .listRead, began: began, ended: await preparationTimings.now(), succeeded: value.isDownloadReady))
            return value
        } catch {
            try? await preparationTimings.record(.init(scope: scope, phase: .listRead, began: began, ended: await preparationTimings.now(), succeeded: false))
            throw error
        }
    }
    public func disconnect() async {
        nativeControlRevision &+= 1; nativeRecoveryOperation = nil
        nativeConnectionAttempt = nil
        readFailures.reset()
        connectIntent = nil; cleanupCount += 1; defer { cleanupCount -= 1 }
        nativeContext = nil; nativeOperation = nil; selectedNativeCard = nil
        preparationSelection = nil
        let opening = nativeOpening; nativeOpening = nil; opening?.cancel()
        let physical = nativePhysical; nativePhysical = nil; await physical?.close()
        if let late = try? await opening?.value { await late.connection.close() }
        await listing.invalidate(); await sessions.disconnect(); await credentials.clear()
    }
    public func makeNativeDownloadSource(_ authorization: ProbeNativeDownloadAuthorization) async throws -> ProbeNativeDownloadSource {
        guard nativeContext == nil, nativeOperation == nil, nativeRecoveryOperation == nil, let card = selectedNativeCard else { throw ProbeNativeDownloadFailure.busy }
        try await sessions.verify(authorization.snapshot.session)
        guard await listing.currentResult()?.snapshot == authorization.snapshot else { throw ProbeNativeDownloadFailure.incompleteList }
        let keys = try await credentials.keys()
        try Task.checkCancellation()
        try await sessions.verify(authorization.snapshot.session)
        guard nativeContext == nil, nativeOperation == nil, nativeRecoveryOperation == nil else { throw ProbeNativeDownloadFailure.busy }
        nativeConnectionAttempt = nil
        nativeRecoveryOperation = nil
        nativeContext = ProbeNativeDownloadContext(authorization: authorization, card: card, keys: keys,
            verifiedViews: [authorization.snapshot.session.generation: authorization.snapshot.session])
        nativeLogicalDrained = false // first audited acquisition performs the barrier inside batch timing
        try Task.checkCancellation()
        guard nativeContext?.authorization.id == authorization.id else { throw ProbeNativeDownloadFailure.revoked }
        return ProbeNativeDownloadSource(authorization: authorization, connector: ProbeNativeDownloadRuntimeConnector(runtime: self), timings: nativeTimings)
    }
    func validateNativeAudit(_ authorization: ProbeNativeDownloadAuthorization) throws {
        guard let context = nativeContext, context.authorization.id == authorization.id else { throw ProbeNativeDownloadFailure.revoked }
        if let issue = context.auditIdentityIssue { throw issue }
    }
    func validateNativeDownload(_ authorization: ProbeNativeDownloadAuthorization, session: SessionContext) throws {
        try validateNativeAudit(authorization)
        guard nativeContext?.revokedForDownload == false, nativeContext?.verifiedViews[session.generation] == session else { throw ProbeNativeDownloadFailure.revoked }
    }
    func acquireNativeDownload(_ authorization: ProbeNativeDownloadAuthorization, attempt: UUID? = nil) async throws -> ProbeNativeDownloadLease {
        try validateNativeAudit(authorization)
        guard nativeOperation == nil, let context = nativeContext else { throw ProbeNativeDownloadFailure.busy }
        let operation = UUID(); nativeOperation = operation
        if !nativeLogicalDrained {
            nativeLogicalDrained = true
            await sessions.disconnect()
        }
        guard nativeOperation == operation, nativeContext?.authorization.id == authorization.id else { throw ProbeNativeDownloadFailure.revoked }
        let radio = self.radio, timings = self.nativeTimings
        let scope = attempt.map(ProbeTimingScope.attempt) ?? nativeTimingScope
        // Bind synchronously before opening. Failure/cleanup never waits for a
        // diagnostic read; a paused UI can query this exact generation later.
        let generation = UUID()
        nativeConnectionAttempt = NativeConnectionAttempt(authorization: authorization.id, operation: operation, generation: generation)
        let work = Task { try await probeOpenNative(radio: radio, context: context, timings: timings, scope: scope, generation: generation) }
        nativeOpening = work
        do {
            let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            nativeOpening = nil
            guard nativeOperation == operation, nativeContext?.authorization.id == authorization.id else { await value.connection.close(); throw CancellationError() }
            nativePhysical = value.connection
            return value
        } catch {
            if nativeContext?.authorization.id == authorization.id, let issue = probeNativeAuditIdentityIssue(error) {
                nativeContext?.revokedForDownload = true
                nativeContext?.auditIdentityIssue = issue
            }
            if nativeOperation == operation { nativeOperation = nil; nativeOpening = nil }
            throw error
        }
    }
    func releaseNativeDownload(_ authorization: ProbeNativeDownloadAuthorization, generation: UUID) {
        guard nativeContext?.authorization.id == authorization.id, nativePhysical?.generation == generation else { return }
        nativePhysical = nil; nativeOperation = nil
    }
    func nativeRead(_ authorization: ProbeNativeDownloadAuthorization, command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        let lease = try await acquireNativeDownload(authorization)
        do {
            let result = try await lease.connection.readOnlyWindow(command: command, body: body)
            await lease.connection.close(); releaseNativeDownload(authorization, generation: lease.connection.generation)
            return result
        } catch {
            await lease.connection.close(); releaseNativeDownload(authorization, generation: lease.connection.generation)
            throw error
        }
    }
    public func snapshot() async throws -> ListSnapshot {
        guard let context = nativeContext else { return try await listing.snapshot() }
        try validateNativeAudit(context.authorization)
        guard nativeOperation == nil else { throw ProbeNativeDownloadFailure.busy }
        let reader = RecordingListing(sessions: ProbeNativeAuditSession(runtime: self, authorization: context.authorization),
            adapter: ProbeNativeAuditListing(runtime: self, authorization: context.authorization), configuration: ListingConfiguration(responseTimeout: .seconds(60)))
        let result: ListSnapshot
        do { result = try await reader.snapshot() }
        catch {
            // RecordingListing deliberately compresses non-listing errors. Only
            // an explicitly latched identity fact may override transportFailure.
            if nativeContext?.authorization.id == context.authorization.id,
               let issue = nativeContext?.auditIdentityIssue { throw issue }
            throw error
        }
        try validateNativeAudit(context.authorization)
        let original = Set(try context.authorization.snapshot.entries.map(ProbeNativeDownloadKey.init))
        if Set(try result.entries.map(ProbeNativeDownloadKey.init)) != original { nativeContext?.revokedForDownload = true }
        else { nativeContext?.verifiedViews[result.session.generation] = result.session }
        return result
    }
    public func reconnectAndSnapshot() async throws -> ListSnapshot {
        // Every native audit request already acquires/authenticates/closes a fresh
        // physical epoch. A separate call necessarily performs another reconnect.
        try await snapshot()
    }

    public func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                              update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        guard !nativeBatchWorking, nativeBatchCancellation == nil, nativeContext == nil, nativeRecoveryOperation == nil else { throw ProbeNativeDownloadFailure.busy }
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
            if nativeContext?.authorization.id == authorization.id { await disconnect() }
            throw error
        }
    }
    public func controlNativeBatch(_ action: ProbeNativeDownloadAction,
                                  update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        guard !nativeBatchWorking, nativeBatchCancellation == nil, nativeRecoveryOperation == nil, let batch = nativeBatch, nativeContext != nil else { throw ProbeNativeDownloadFailure.busy }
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
              let batch = nativeBatch, let context = nativeContext else { throw ProbeBatchIssue.busy }
        let operation = UUID(), authorization = context.authorization.id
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
        if let current = nativeContext, current.authorization.id != authorization { throw ProbeBatchIssue.cancelled }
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
                nativeContext = nil; nativeBatch = nil; await credentials.clear()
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
