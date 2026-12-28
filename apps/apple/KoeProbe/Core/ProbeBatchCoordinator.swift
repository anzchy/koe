import Foundation
import KoeProtocol
import KoeDownload
import KoeSession

// One coordinator instance owns one explicitly selected batch. Native integration
// must declare the KoeDownload product on KoeProbeCore (manifest owned elsewhere).
// Timings, when supplied, must use the SAME clock as this coordinator/source.
// All timings are raw monotonic boundaries; no filename/SN/key is logged and no
// P0 throughput threshold, decoder result or performance adoption is fabricated.
// One queue contains ONLY the current authorized item. Future requests are not
// enqueued until A/B/C audit barriers pass, so DownloadQueue's normal advance()
// cannot accidentally start the next recording before retention verification.
public actor ProbeBatchCoordinator {
    public let timings: ProbeTimingRecorder
    private let source: any DownloadSource
    private let auditor: any ProbeCardAuditing
    private let directory: DownloadDirectory
    private let clock: any DownloadClock
    private var baseline: ListSnapshot?
    private var ledger = DownloadBatchLedger()
    private var state: ProbeBatchState = .idle
    private var currentIndex = 0
    private var itemReports: [UUID: ProbeBatchItemReport] = [:]
    private var reportHistory: [UUID: [ProbeBatchItemReport]] = [:]
    private var worker: Task<Void, Never>?
    private var workerOwner: UUID?
    private var queue: DownloadQueue?
    private var queueOwner: UUID?
    private var auditTask: Task<ListSnapshot, any Error>?
    private var cancelled = false
    private var controlling = false
    private var selectionInvalid = false
    private var identityInvalid = false
    private var beganAt: Duration?
    private var endedAt: Duration?
    private var terminalSettled = false
    private var cancellationTask: Task<Void,Never>?
    private var controlWaiters: [CheckedContinuation<Void,Never>] = []
    private var lastTime: Duration = .zero
    private var sampleSequence: UInt64 = 0
    private var latestSequence: UInt64 = 0
    private var queuedAt: [UUID: Duration] = [:]
    private var itemBeganAt: [UUID: Duration] = [:]
    private var pausedAt: Duration?
    private var pausedItem: UUID?
    private var pausedItems: Set<UUID> = []
    private var lastSuccessfulRetentionAt: Duration?
    private var lastProgress: Duration?
    private var observers: [UUID: AsyncStream<ProbeBatchEvent>.Continuation] = [:]
    private enum RecoveryIntent { case stopCurrent, switchTarget(UUID) }
    private struct RecoveryLease {
        let id = UUID()
        let item: UUID
        let owner: UUID
        let worker: Task<Void, Never>
        let queue: DownloadQueue
        let intent: RecoveryIntent
    }
    private var recoveryControl: RecoveryLease?
    private var recoveryInterruption: RecoveryLease?
    private var recoveryRegistrations: [CheckedContinuation<Void, Never>] = []
    func waitForRecoveryInterruptionForTesting() async {
        if recoveryInterruption == nil { await withCheckedContinuation { recoveryRegistrations.append($0) } }
    }

    public init(source: any DownloadSource, auditor: any ProbeCardAuditing, directory: DownloadDirectory,
                clock: any DownloadClock, timings: ProbeTimingRecorder? = nil) {
        self.source = source; self.auditor = auditor; self.directory = directory; self.clock = clock
        self.timings = timings ?? ProbeTimingRecorder(clock: clock)
    }
    deinit { worker?.cancel(); auditTask?.cancel(); for observer in observers.values { observer.finish() } }
    public func updates() -> AsyncStream<ProbeBatchEvent> {
        let id = UUID(), stream = AsyncStream<ProbeBatchEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
        observers[id] = stream.continuation
        stream.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream.stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func emit(_ event: ProbeBatchEvent) { for observer in observers.values { observer.yield(event) } }
    private func setState(_ value: ProbeBatchState) { state = value; emit(.state(value)) }
    public func reports() -> [ProbeBatchItemReport] { ledger.items.compactMap { itemReports[$0.id] } }
    public func history(for id: UUID) -> [ProbeBatchItemReport] { reportHistory[id] ?? [] }
    public func snapshot() -> ProbeBatchSnapshot {
        ProbeBatchSnapshot(state: state, progress: ledger.snapshot,
            currentItemID: ledger.items.indices.contains(currentIndex) ? ledger.items[currentIndex].id : nil,
            reports: reports(), beganAt: beganAt, endedAt: endedAt)
    }
    public func waitUntilSettled() async {
        // Cancellation or a new worker can start while an earlier join suspends.
        // Recheck actor-owned barriers after every join, not just the entry task.
        // Worker/control/cleanup implementations must use their direct joins,
        // never this public aggregate join (which would wait on themselves).
        while true {
            let task = worker
            await task?.value
            await waitForControl()
            if let cleanup = cancellationTask { await cleanup.value }
            if worker == nil, !controlling { return }
        }
    }
    private func now() async throws -> Duration {
        sampleSequence &+= 1; let sequence = sampleSequence
        let value = await clock.elapsed()
        guard value >= .zero else { throw ProbeBatchIssue.invalidTiming }
        // Reentrant callers may resume out of order; an older sample is not
        // evidence that the shared monotonic clock moved backwards.
        if sequence > latestSequence {
            guard value >= lastTime else { throw ProbeBatchIssue.invalidTiming }
            latestSequence = sequence; lastTime = value
        }
        return value
    }
    private func record(_ phase: ProbeTimingPhase, item: UUID?, from: Duration, to: Duration, requestBoundary: ProbeTimingRequestBoundary = .unverifiedSourceBegin, succeeded: Bool? = nil) async throws {
        try await timings.record(ProbeTimingInterval(scope: item.map(ProbeTimingScope.item) ?? .batch, phase: phase, began: from, ended: to, succeeded: succeeded, requestBoundary: requestBoundary))
    }
    private func progress(force: Bool = false) async {
        guard let time = try? await now() else { return }
        if force || lastProgress == nil || time - lastProgress! >= .milliseconds(200) {
            lastProgress = time; emit(.progress(snapshot()))
        }
    }
    public func start(requests: [DownloadRequest], baseline: ListSnapshot) async throws {
        guard state == .idle, worker == nil, !controlling else { throw ProbeBatchIssue.busy }
        let catalog = try ProbeAuditRules.catalog(baseline)
        guard !requests.isEmpty, requests.count <= catalog.count else { throw ProbeBatchIssue.invalidSelection }
        var selected: Set<ProbeOriginalKey> = [], prepared = DownloadBatchLedger()
        for request in requests {
            guard request.session == baseline.session else { throw ProbeBatchIssue.identityChanged }
            let key = try ProbeOriginalKey(request.entry)
            guard catalog.contains(key), selected.insert(key).inserted else { throw ProbeBatchIssue.invalidSelection }
            _ = try prepared.append(request)
        }
        self.baseline = baseline; ledger = prepared; currentIndex = 0; setState(.running)
        do { beganAt = try await now() } catch { setState(.paused(.invalidTiming)); throw error }
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
        for item in ledger.items { queuedAt[item.id] = beganAt; itemBeganAt[item.id] = beganAt }
        launch()
    }
    private func launch() {
        endedAt = nil; setState(.running)
        let owner = UUID(); workerOwner = owner
        worker = Task { [weak self] in guard let self else { return }; await self.run(owner: owner) }
    }
    private func run(owner: UUID) async {
        defer {
            if queueOwner == owner { queue = nil; queueOwner = nil }
            if workerOwner == owner { worker = nil; workerOwner = nil }
        }
        while currentIndex < ledger.items.count, !cancelled, !Task.isCancelled {
            let item = ledger.items[currentIndex]
            do {
                let started = try await now()
                if let queued = queuedAt[item.id] { try await record(.queued, item: item.id, from: queued, to: started) }
                let before = await observe(.before)
                guard !cancelled, !Task.isCancelled else { break }
                guard before.issue == nil, let fresh = before.snapshot, let baseline else {
                    let issue = before.issue ?? ProbeBatchIssue.auditUnavailable
                    saveReport(item: item.id, download: DownloadReport(download: .failed(.interrupted), retention: RetentionResult(status: .unknown)), observations: [before], issue: issue)
                    throw issue
                }
                try ProbeAuditRules.check(fresh, against: baseline)
                let key = try ProbeOriginalKey(item.request.entry)
                let matches = try fresh.entries.filter { try ProbeOriginalKey($0) == key }
                guard matches.count == 1, let original = matches.first else { throw ProbeBatchIssue.ambiguousOriginal }
                let request = DownloadRequest(session: fresh.session, entry: original, candidate: item.request.candidate, forceDownload: item.request.forceDownload)
                let download = try await download(request, item: item.id, before: before, owner: owner)
                if case .saved = download.download {
                    if cancelled || Task.isCancelled { break }
                    await auditSaved(item: item.id)
                    guard !cancelled, let report = itemReports[item.id], report.issue == nil,
                          report.report.retention.status == .present, !selectionInvalid else { break }
                    // An explicit recovery owner joins this worker before
                    // changing the outer ledger/index. Never advance past it.
                    if interrupted(item: item.id, owner: owner) { break }
                    currentIndex += 1
                } else {
                    let ended = try await now()
                    if let began = itemBeganAt[item.id] { try await record(.itemEndToEnd, item: item.id, from: began, to: ended, succeeded: false) }
                    if !cancelled { setState(.paused(selectionInvalid ? .reselectRequired : .downloadFailed)) }; break
                }
            } catch {
                let issue = error as? ProbeBatchIssue ?? .downloadFailed
                if cancelled || Task.isCancelled { break }
                invalidateSelectionIfNeeded(issue)
                if let old = itemReports[item.id], case .saved = old.report.download {
                    saveReport(item: item.id, download: old.report, observations: old.observations, issue: issue)
                } else { try? ledger.update(item.id, state: .failed) }
                if itemReports[item.id] == nil {
                    saveReport(item: item.id, download: DownloadReport(download: .failed(.interrupted), retention: RetentionResult(status: .unknown)), observations: [], issue: issue)
                }
                setState(.paused(issue)); break
            }
        }
        if cancelled {
            // The cancel owner waits for this worker and all control cleanup;
            // only it can publish the final cancelled wall/denominator.
            setState(.cancelled)
        } else if Task.isCancelled {
            if recoveryInterruption?.owner == owner {
                setState(.paused(identityInvalid ? .identityChanged : (selectionInvalid ? .reselectRequired : .downloadFailed)))
            }
            else { await settleTerminal(.cancelled, at: try? await now()) }
        } else if currentIndex == ledger.items.count {
            let terminal: ProbeBatchState = ledger.snapshot.skippedCount == 0 && ledger.snapshot.cancelledCount == 0 ? .completed : .partial
            let end = ledger.items.last?.state == .saved ? lastSuccessfulRetentionAt : (try? await now())
            await settleTerminal(terminal, at: end)
        } else if case .paused = state, !switching(owner: owner) {
            // Preserve the existing provisional snapshot endpoint, but never
            // publish it as a terminal batch wall. Launch clears it on recovery.
            let paused = try? await now()
            if !cancelled, !terminalSettled, !Task.isCancelled, case .paused = state {
                endedAt = paused; pausedAt = paused
                if ledger.items.indices.contains(currentIndex) { pausedItem = ledger.items[currentIndex].id; pausedItems.insert(pausedItem!) }
            }
        }
        await progress(force: true)
    }
    private func interrupted(item: UUID, owner: UUID) -> Bool {
        recoveryInterruption?.item == item && recoveryInterruption?.owner == owner
    }
    private func switching(owner: UUID) -> Bool {
        guard let lease = recoveryInterruption, lease.owner == owner else { return false }
        if case .switchTarget = lease.intent { return true }; return false
    }
    private func releaseQueue(_ current: DownloadQueue, owner: UUID) {
        if queueOwner == owner, queue === current { queue = nil; queueOwner = nil }
    }
    private func download(_ request: DownloadRequest, item: UUID, before: ProbeAuditObservation, owner: UUID) async throws -> DownloadReport {
        let observed = ProbeBatchSource(source: source, item: item, timings: timings)
        let current = DownloadQueue(source: observed, directory: directory, clock: clock)
        queue = current; queueOwner = owner
        let queueID = try await current.enqueue(request), stream = await current.events(for: queueID)
        try ledger.update(item, state: .connecting); emit(.itemState(item, .connecting)); await progress(force: true)
        var first: Duration?, last: Duration?, validation: Duration?, effective: UInt64 = 0
        do {
            try await current.start()
            for try await event in stream {
                switch event {
                case .effectiveBytes(let received, _):
                    guard !cancelled, received > effective else { continue }
                    let time = try await now(); first = first ?? time; last = time; effective = received
                    try ledger.update(item, state: .receiving, received: received); await progress()
                case .validating:
                    validation = try await now(); try ledger.update(item, state: .validating)
                    emit(.itemState(item, .validating)); await progress(force: true)
                case .finished: break
                }
            }
        } catch { await current.cancel() }
        if cancelled || Task.isCancelled { await current.cancel() }
        // A core close barrier may publish a saved copy even if cancellation
        // races with cleanup. Never replace that report by a guessed failure.
        guard let result = await current.report(for: queueID) else { await current.shutdown(); throw ProbeBatchIssue.downloadFailed }
        // Publish the authoritative saved outcome before any fallible timing
        // work. Later audit/clock failures cannot erase its local-copy reference.
        saveReport(item: item, download: result, observations: [before], issue: nil)
        if case .saved = result.download {
            effective = request.entry.byteCount // authoritative even if cancellation detached byte observations
            try ledger.update(item, state: .saved, received: request.entry.byteCount)
        } else {
            if interrupted(item: item, owner: owner), case .cancelled = result.download { try ledger.cancel(item) }
            else { try ledger.update(item, state: cancelled ? .cancelled : .failed, received: effective) }
            if await current.failureHistory(for: queueID).contains(.reselectRequired) { selectionInvalid = true }
        }
        let time: Duration
        do { time = try await now() } catch { await current.shutdown(); releaseQueue(current, owner: owner); throw error }
        let captured = await observed.requestTiming()
        do { if let captured {
            let requested = captured.time, boundary = captured.boundary
            let saved: Duration? = { if case .saved = result.download { return time }; return nil }()
            await timings.append(ProbeTransferTiming(itemID: item, requestedAt: requested,
                firstEffectiveByteAt: first, lastEffectiveByteAt: last, savedAt: saved, endedAt: time, effectiveBytes: effective, requestBoundary: boundary))
            if let first { try await record(.firstByteWait, item: item, from: requested, to: first, requestBoundary: boundary) }
            if let first, let last { try await record(.receiving, item: item, from: first, to: last) }
            if let validation { try await record(.validationAndSave, item: item, from: validation, to: time, succeeded: saved != nil) }
            if let saved { try await record(.requestToSaved, item: item, from: requested, to: saved, requestBoundary: boundary) }
        } } catch { await current.shutdown(); releaseQueue(current, owner: owner); throw error }
        await current.shutdown(); releaseQueue(current, owner: owner)
        emit(.itemState(item, { if case .saved = result.download { return .saved }; if case .cancelled = result.download { return .cancelled }; return cancelled ? .cancelled : .failed }()))
        await progress(force: true)
        return result
    }
    private func observe(_ point: ProbeAuditPoint) async -> ProbeAuditObservation {
        let began = (try? await now()) ?? lastTime
        guard !cancelled, !Task.isCancelled else {
            return ProbeAuditObservation(point: point, at: began, snapshot: nil, issue: .cancelled)
        }
        if ledger.items.indices.contains(currentIndex) { emit(.auditing(ledger.items[currentIndex].id, point)) }
        do {
            let auditor = self.auditor
            let scope: ProbeTimingScope = ledger.items.indices.contains(currentIndex) ? .item(ledger.items[currentIndex].id) : .batch
            let work = Task {
                if let timed = auditor as? any ProbeTimingContext { await timed.useTimingScope(scope) }
                try Task.checkCancellation()
                return try await (point == .reconnected ? auditor.reconnectAndSnapshot() : auditor.snapshot())
            }
            auditTask = work
            defer { auditTask = nil }
            let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            var issue: ProbeBatchIssue?
            do {
                guard let baseline else { throw ProbeBatchIssue.invalidSelection }
                try ProbeAuditRules.check(value, against: baseline)
            } catch { issue = error as? ProbeBatchIssue ?? .auditUnavailable }
            if let issue { invalidateSelectionIfNeeded(issue) }
            let ended = (try? await now()) ?? lastTime
            try? await record(point == .reconnected ? .reconnect : .listRead,
                              item: ledger.items.indices.contains(currentIndex) ? ledger.items[currentIndex].id : nil, from: began, to: ended, succeeded: issue == nil)
            return ProbeAuditObservation(point: point, at: ended, snapshot: value, issue: issue)
        } catch {
            let issue = error as? ProbeBatchIssue ?? (cancelled ? .cancelled : .auditUnavailable)
            invalidateSelectionIfNeeded(issue)
            return ProbeAuditObservation(point: point, at: (try? await now()) ?? lastTime, snapshot: nil, issue: issue)
        }
    }
    private func invalidateSelectionIfNeeded(_ issue: ProbeBatchIssue) {
        if issue == .identityChanged { identityInvalid = true }
        if [.identityChanged, .catalogChanged, .ambiguousOriginal, .invalidSelection, .reselectRequired].contains(issue) { selectionInvalid = true }
    }
    private func reliable(_ observation: ProbeAuditObservation) -> Set<ProbeOriginalKey>? {
        guard let snapshot = observation.snapshot, let baseline,
              snapshot.session.identity == baseline.session.identity else { return nil }
        return try? ProbeAuditRules.catalog(snapshot)
    }
    private func saveReport(item: UUID, download: DownloadReport, observations: [ProbeAuditObservation], issue: ProbeBatchIssue?) {
        let value = ProbeBatchItemReport(id: item, ordinal: (ledger.items.firstIndex { $0.id == item } ?? 0) + 1,
            report: download, observations: observations, issue: issue)
        itemReports[item] = value; reportHistory[item, default: []].append(value); emit(.report(value))
    }
    private func auditSaved(item: UUID) async {
        guard let old = itemReports[item], case .saved = old.report.download else { return }
        let began = (try? await now()) ?? lastTime
        var observations = old.observations
        let after = await observe(.after); observations.append(after)
        var reconnected: ProbeAuditObservation?
        if after.issue != .identityChanged, !cancelled, !Task.isCancelled {
            reconnected = await observe(.reconnected); observations.append(reconnected!)
        }
        let key = try? ProbeOriginalKey(ledger.items[currentIndex].request.entry)
        let status: RetentionStatus
        if old.report.retention.status == .anomalous { status = .anomalous }
        else if let key, let b = reliable(after), let reconnected, let c = reliable(reconnected) {
            status = b.contains(key) && !c.contains(key) ? .anomalous : (c.contains(key) ? .present : .absent)
        } else { status = .unknown }
        // A later identity conflict must never be hidden by an earlier temporary
        // or catalog error. This latch belongs to the coordinator independently
        // of any native Runtime/transport identity barrier.
        let issue: ProbeBatchIssue? = identityInvalid ? .identityChanged : (after.issue ?? reconnected?.issue ?? (status == .present ? nil : .auditUnavailable))
        let download = DownloadReport(download: old.report.download, retention: RetentionResult(status: status, observations: observations.compactMap(\.snapshot)))
        saveReport(item: item, download: download, observations: observations, issue: issue)
        let auditEnded: Duration? = reconnected?.at ?? after.at
        if let ended = auditEnded {
            if status == .present, issue == nil, !selectionInvalid, !cancelled { lastSuccessfulRetentionAt = ended }
            try? await record(.retentionReview, item: item, from: began, to: ended, succeeded: status == .present && issue == nil)
            if let start = itemBeganAt[item] {
                try? await record(.itemEndToEnd, item: item, from: start, to: ended, succeeded: status == .present && issue == nil && !selectionInvalid && !cancelled)
            }
            if status == .present, issue == nil, !pausedItems.contains(item) {
                try? await timings.record(.init(scope: .item(item), phase: .manualPause, began: ended, ended: ended, observation: .notOccurred))
            }
        }
        if !cancelled, status != .present || issue != nil || selectionInvalid { setState(.paused(issue ?? .reselectRequired)) }
    }
    private func settleTerminal(_ terminal: ProbeBatchState, at end: Duration?) async {
        guard !terminalSettled, terminal == .cancelled || !cancelled else { return }
        // Claim the authoritative endpoint before the recorder await. A late
        // cancel cannot replace a completed batch or append a competing wall.
        terminalSettled = true; endedAt = end; setState(terminal)
        if let beganAt, let end {
            try? await record(.batchEndToEnd, item: nil, from: beganAt, to: end, succeeded: terminal == .completed)
        }
    }
    private func finishControl() {
        controlling = false
        let waiting = controlWaiters; controlWaiters = []
        for waiter in waiting { waiter.resume() }
    }
    private func waitForControl() async {
        if controlling { await withCheckedContinuation { controlWaiters.append($0) } }
    }
    private func endManualPause(at time: Duration) async throws {
        guard let began = pausedAt else { return }
        let item = pausedItem
        pausedAt = nil; pausedItem = nil // claim before awaiting a shared recorder
        try await record(.manualPause, item: item, from: began, to: time)
    }
    public func recheckRetention(for id: UUID) async throws {
        guard !identityInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard worker == nil, !controlling, case .paused = state,
              ledger.items.indices.contains(currentIndex), ledger.items[currentIndex].id == id else { throw ProbeBatchIssue.busy }
        guard let report = itemReports[id], case .saved = report.report.download else { throw ProbeBatchIssue.invalidSelection }
        guard report.issue != .identityChanged else { throw ProbeBatchIssue.reselectRequired }
        controlling = true; defer { finishControl() }
        let pauseEnded = try await now(); try await endManualPause(at: pauseEnded)
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
        await auditSaved(item: id)
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
        if !cancelled, !selectionInvalid, let result = itemReports[id], result.issue == nil, result.report.retention.status == .present {
            setState(.paused(.awaitingUserResume))
        }
        let settled = try? await now()
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
        // Existing readers use this provisional retention endpoint when the
        // last item awaits acknowledgement. No terminal interval is recorded.
        if !cancelled, !terminalSettled {
            endedAt = state == .paused(.awaitingUserResume) ? lastSuccessfulRetentionAt : settled
        }
        if !cancelled { pausedAt = settled; pausedItem = id; pausedItems.insert(id) }
        await progress(force: true)
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
    }
    public func resumeAfterAudit() async throws {
        guard !identityInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard worker == nil, !controlling, case .paused = state else { throw ProbeBatchIssue.busy }
        guard !selectionInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard let current = ledger.items.indices.contains(currentIndex) ? itemReports[ledger.items[currentIndex].id] : nil,
              current.issue == nil, current.report.retention.status == .present else { throw ProbeBatchIssue.auditUnavailable }
        controlling = true; defer { finishControl() }
        if currentIndex + 1 == ledger.items.count {
            let acknowledged = try await now(); try await endManualPause(at: acknowledged)
            guard !cancelled else { throw ProbeBatchIssue.cancelled }
            currentIndex += 1
            let terminal: ProbeBatchState = ledger.snapshot.skippedCount == 0 && ledger.snapshot.cancelledCount == 0 ? .completed : .partial
            // A final UI acknowledgement does not extend the last completed
            // retention boundary; its manual pause remains a separate record.
            await settleTerminal(terminal, at: lastSuccessfulRetentionAt)
            await progress(force: true)
        } else {
            let pauseEnded = try await now(); try await endManualPause(at: pauseEnded)
            guard !cancelled else { throw ProbeBatchIssue.cancelled }
            currentIndex += 1; launch()
        }
    }
    public func retryCurrentDownload() async throws {
        guard worker == nil, !controlling, case .paused = state else { throw ProbeBatchIssue.busy }
        guard ledger.items.indices.contains(currentIndex) else { throw ProbeBatchIssue.invalidSelection }
        let id = ledger.items[currentIndex].id
        if let report = itemReports[id], case .saved = report.report.download { throw ProbeBatchIssue.savedCopyCannotBeRedownloaded }
        guard !selectionInvalid else { throw ProbeBatchIssue.reselectRequired }
        controlling = true; defer { finishControl() }
        let queued = try await now(); try await endManualPause(at: queued)
        queuedAt[id] = queued
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
        if ledger.items[currentIndex].state == .cancelled {
            guard let report = itemReports[id], case .cancelled = report.report.download else { throw ProbeBatchIssue.invalidSelection }
            try ledger.update(id, state: .waiting, received: 0)
        } else { try ledger.retry(id) }
        itemReports.removeValue(forKey: id); launch()
    }
    private func reserveRecovery(_ intent: RecoveryIntent, expectedCurrent: UUID? = nil) throws -> RecoveryLease {
        guard !cancelled, !Task.isCancelled else { throw ProbeBatchIssue.cancelled }
        guard !identityInvalid, !selectionInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard !controlling, state == .running, let worker, let owner = workerOwner,
              let queue, queueOwner == owner, ledger.items.indices.contains(currentIndex) else { throw ProbeBatchIssue.busy }
        let item = ledger.items[currentIndex]
        guard expectedCurrent == nil || expectedCurrent == item.id else { throw ProbeBatchIssue.invalidSelection }
        guard item.state != .saved else { throw ProbeBatchIssue.savedCopyCannotBeRedownloaded }
        guard [.connecting, .receiving, .awaitingCompletion, .awaitingWindowEnd, .validating].contains(item.state) else { throw ProbeBatchIssue.busy }
        guard ledger.snapshot.unresolvedFailures == 0 else { throw ProbeBatchIssue.busy }
        let lease = RecoveryLease(item: item.id, owner: owner, worker: worker, queue: queue, intent: intent)
        controlling = true; recoveryControl = lease
        return lease
    }
    private func beginRecoveryInterruption(_ lease: RecoveryLease) {
        recoveryInterruption = lease
        let registrations = recoveryRegistrations; recoveryRegistrations = []
        for registration in registrations { registration.resume() }
    }
    private func validateRecoveryOwnership(_ lease: RecoveryLease) throws {
        guard !cancelled, !Task.isCancelled else { throw ProbeBatchIssue.cancelled }
        guard controlling, recoveryControl?.id == lease.id else { throw ProbeBatchIssue.busy }
        guard !identityInvalid, !selectionInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard ledger.items.indices.contains(currentIndex), ledger.items[currentIndex].id == lease.item else { throw ProbeBatchIssue.invalidSelection }
        if case .switchTarget(let id) = lease.intent {
            guard let target = ledger.items.first(where: { $0.id == id }), target.state == .waiting,
                  target.id != lease.item else { throw ProbeBatchIssue.invalidSelection }
        }
    }
    private func validateRecovery(_ lease: RecoveryLease, afterClosing: Bool = false) throws {
        try validateRecoveryOwnership(lease)
        if !afterClosing {
            guard ledger.items[currentIndex].state != .saved else { throw ProbeBatchIssue.savedCopyCannotBeRedownloaded }
            guard workerOwner == lease.owner, queueOwner == lease.owner, queue === lease.queue else { throw ProbeBatchIssue.busy }
        } else {
            guard worker == nil, queue == nil else { throw ProbeBatchIssue.busy }
        }
    }
    private func finishRecovery(_ lease: RecoveryLease) {
        guard recoveryControl?.id == lease.id else { return }
        recoveryControl = nil
        if recoveryInterruption?.id == lease.id { recoveryInterruption = nil }
        if worker == nil, case .paused = state, pausedAt == nil {
            pausedAt = lastTime
            if ledger.items.indices.contains(currentIndex) { pausedItem = ledger.items[currentIndex].id; pausedItems.insert(lease.item) }
        }
        finishControl()
    }
    private func finishUnstartedSavedAudit(_ lease: RecoveryLease) async throws {
        guard let report = itemReports[lease.item], case .saved = report.report.download else { return }
        if report.issue == nil, report.report.retention.status == .present { return }
        // Cancellation may win after save but before the planned post checks.
        // Finish that original plan; never silently retry an already failed
        // retention observation or replace a stronger identity/anomaly fact.
        guard report.observations.count == 1, report.observations.first?.point == .before,
              report.issue == nil else { throw report.issue ?? ProbeBatchIssue.auditUnavailable }
        await auditSaved(item: lease.item)
        try validateRecovery(lease, afterClosing: true)
    }
    private func drainRecovery(_ lease: RecoveryLease) async throws {
        await lease.queue.cancel()
        let afterClose: ProbeBatchIssue?
        do { try validateRecoveryOwnership(lease); afterClose = nil }
        catch { afterClose = error as? ProbeBatchIssue ?? .busy }
        // Even a superseded/cancelled control still owes its captured worker's
        // cleanup. Never release the lease early or join a replacement worker.
        await lease.worker.value
        try validateRecovery(lease, afterClosing: true)
        if let afterClose { throw afterClose }
    }
    public func cancelCurrentDownload() async throws {
        let lease = try reserveRecovery(.stopCurrent)
        defer { finishRecovery(lease) }
        try validateRecovery(lease)
        beginRecoveryInterruption(lease)
        lease.worker.cancel()
        try await drainRecovery(lease)
        try validateRecovery(lease, afterClosing: true)
        try await finishUnstartedSavedAudit(lease)
        try validateRecovery(lease, afterClosing: true)
        // A saved copy can win the queue's close barrier. Retain it and its
        // completed retention audit; cancellation cannot turn it into a retry.
        guard let report = itemReports[lease.item] else { throw ProbeBatchIssue.downloadFailed }
        if case .saved = report.report.download,
           report.issue == nil, report.report.retention.status == .present { setState(.paused(.awaitingUserResume)) }
        else if case .running = state { setState(.paused(.downloadFailed)) }
        await progress(force: true)
        try validateRecovery(lease, afterClosing: true)
    }
    public func switchImmediately(to id: UUID, confirmed: Bool) async throws -> Bool {
        try await performImmediateSwitch(to: id, expectedCurrent: nil, confirmed: confirmed)
    }
    public func switchImmediately(to id: UUID, expectedCurrent: UUID, confirmed: Bool) async throws -> Bool {
        try await performImmediateSwitch(to: id, expectedCurrent: expectedCurrent, confirmed: confirmed)
    }
    private func performImmediateSwitch(to id: UUID, expectedCurrent: UUID?, confirmed: Bool) async throws -> Bool {
        guard confirmed else { return false }
        guard let target = ledger.items.first(where: { $0.id == id }), target.state == .waiting else { throw ProbeBatchIssue.invalidSelection }
        // The lease's item is the confirmed current; every later ownership
        // validation compares that same item, never a newer observed current.
        let lease = try reserveRecovery(.switchTarget(id), expectedCurrent: expectedCurrent)
        defer { finishRecovery(lease) }
        let verification: DownloadVerification
        do { verification = try await source.verify(target.request) }
        catch {
            try validateRecovery(lease)
            if let issue = error as? ProbeBatchIssue {
                invalidateSelectionIfNeeded(issue)
                throw issue
            }
            if error as? DownloadIssue == .reselectRequired { selectionInvalid = true; throw ProbeBatchIssue.reselectRequired }
            throw ProbeBatchIssue.auditUnavailable
        }
        try validateRecovery(lease)
        switch verification {
        case .unchanged: break
        case .changed: selectionInvalid = true; throw ProbeBatchIssue.reselectRequired
        case .unknown: throw ProbeBatchIssue.auditUnavailable
        }
        beginRecoveryInterruption(lease)
        lease.worker.cancel()
        try await drainRecovery(lease)
        try validateRecovery(lease, afterClosing: true)
        try await finishUnstartedSavedAudit(lease)
        try validateRecovery(lease, afterClosing: true)
        guard let report = itemReports[lease.item] else { throw ProbeBatchIssue.downloadFailed }
        switch report.report.download {
        case .saved:
            guard report.issue == nil, report.report.retention.status == .present else { throw report.issue ?? ProbeBatchIssue.auditUnavailable }
        case .cancelled: break
        case .failed: throw ProbeBatchIssue.downloadFailed
        }
        let waiting = ledger.items.filter { $0.state == .waiting }.map(\.id)
        try ledger.reorderWaiting([id] + waiting.filter { $0 != id })
        guard let index = ledger.items.firstIndex(where: { $0.id == id }) else { throw ProbeBatchIssue.invalidSelection }
        currentIndex = index; recoveryInterruption = nil
        // No cancelled/failed item is re-enqueued. The normal worker performs
        // the new full-list/same-card audit before issuing the waiting target.
        launch()
        return true
    }
    public func skipFailedAndContinue() async throws {
        guard worker == nil, !controlling, case .paused = state else { throw ProbeBatchIssue.busy }
        guard !selectionInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard ledger.items.indices.contains(currentIndex) else { throw ProbeBatchIssue.invalidSelection }
        let id = ledger.items[currentIndex].id
        let originalState = ledger.items[currentIndex].state
        try validateSkippableCurrent(id, state: originalState)
        controlling = true; defer { finishControl() }
        let pauseEnded = try await now()
        try validateSkippableCurrent(id, state: originalState)
        try await endManualPause(at: pauseEnded)
        try validateSkippableCurrent(id, state: originalState)
        let observed = await observe(.before)
        guard !cancelled else { throw ProbeBatchIssue.cancelled }
        guard observed.issue == nil else {
            let issue = observed.issue!; setState(.paused(issue)); pausedAt = lastTime; pausedItem = id
            throw issue
        }
        try validateSkippableCurrent(id, state: originalState)
        // Kit's ledger skips failed entries only. This constrained, synchronous
        // transition emits no new download/report and preserves the cancelled
        // report/history. It never marks an unsaved entry as saved.
        if originalState == .cancelled { try ledger.update(id, state: .failed) }
        try ledger.skip(id); currentIndex += 1; launch()
    }
    private func validateSkippableCurrent(_ id: UUID, state expected: DownloadItemState) throws {
        guard !cancelled, !Task.isCancelled else { throw ProbeBatchIssue.cancelled }
        guard !identityInvalid, !selectionInvalid else { throw ProbeBatchIssue.reselectRequired }
        guard ledger.items.indices.contains(currentIndex), ledger.items[currentIndex].id == id,
              ledger.items[currentIndex].state == expected,
              let report = itemReports[id] else { throw ProbeBatchIssue.invalidSelection }
        if case .saved = report.report.download { throw ProbeBatchIssue.savedCopyCannotBeRedownloaded }
        if expected == .saved { throw ProbeBatchIssue.savedCopyCannotBeRedownloaded }
        guard expected == .failed || expected == .cancelled else { throw ProbeBatchIssue.invalidSelection }
        if expected == .cancelled {
            guard case .cancelled = report.report.download else { throw ProbeBatchIssue.invalidSelection }
        }
    }
    public func cancel() async {
        if let cancellationTask { await cancellationTask.value; return }
        guard !terminalSettled else { return }
        cancelled = true; endedAt = nil; setState(.cancelled)
        let task = worker, audit = auditTask
        let cleanup = Task { [self] in await finishCancellation(worker: task, audit: audit) }
        cancellationTask = cleanup
        await cleanup.value
    }
    private func finishCancellation(worker task: Task<Void,Never>?, audit: Task<ListSnapshot,any Error>?) async {
        if let point = try? await now() { try? await endManualPause(at: point) }
        task?.cancel(); audit?.cancel()
        await queue?.cancel(); await task?.value
        _ = await audit?.result
        await waitForControl()
        for item in ledger.items where item.state != .saved && item.state != .skipped {
            try? ledger.cancel(item.id)
            let old = itemReports[item.id]
            saveReport(item: item.id, download: DownloadReport(download: .cancelled, retention: RetentionResult(status: .unknown)),
                       observations: old?.observations ?? [], issue: .cancelled)
        }
        await settleTerminal(.cancelled, at: try? await now())
        await progress(force: true)
    }
}

private actor ProbeBatchSource: DownloadSource {
    let source: any DownloadSource
    let item: UUID
    let timings: ProbeTimingRecorder
    var requested: Duration?
    var sourceAttempt: UUID?
    init(source: any DownloadSource, item: UUID, timings: ProbeTimingRecorder) { self.source = source; self.item = item; self.timings = timings }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification {
        if let timed = source as? any ProbeTimingContext { await timed.useTimingScope(.item(item)) }
        try Task.checkCancellation()
        return try await source.verify(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        sourceAttempt = attempt; requested = await timings.now(); await timings.associate(attempt: attempt, item: item)
        if let timed = source as? any ProbeTimingContext { await timed.useTimingScope(.attempt(attempt)) }
        try Task.checkCancellation()
        return try await source.begin(request, attempt: attempt)
    }
    func end(attempt: UUID) async { await source.end(attempt: attempt) }
    func requestTiming() async -> (time: Duration, boundary: ProbeTimingRequestBoundary)? {
        if let sourceAttempt, let provider = source as? any ProbeCommandTimingProviding,
           let time = await provider.commandSubmissionTime(for: sourceAttempt) { return (time, .commandSubmission) }
        return requested.map { ($0, .unverifiedSourceBegin) }
    }
}
