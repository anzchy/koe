import Foundation
import KoeProtocol

// One actor owns queue state, reception, timer generations and publication. No
// connection implementation, global state, database, automatic retry or device I/O.
public actor DownloadQueue: DownloadProviding {
    private var ledger = DownloadBatchLedger()
    private let source: any DownloadSource
    private let directory: DownloadDirectory
    private let clock: any DownloadClock
    private let timing: DownloadTiming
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
    private var itemObservers: [UUID: AsyncThrowingStream<DownloadEvent, Error>.Continuation] = [:]
    private var reports: [UUID: DownloadReport] = [:]
    private var history: [UUID: [DownloadIssue]] = [:]
    private var lastProgress: Duration?
    private var progressDirty = false

    public init(source: any DownloadSource, directory: DownloadDirectory, clock: any DownloadClock = MonotonicDownloadClock(), timing: DownloadTiming = DownloadTiming()) {
        self.source = source; self.directory = directory; self.clock = clock; self.timing = timing
    }
    @discardableResult public func enqueue(_ request: DownloadRequest) throws -> UUID {
        guard request.entry.byteCount > 0, request.entry.byteCount <= ReceiveLimits.maximumFileBytes else { throw DownloadIssue.invalidSize }
        guard timing.stalledAfter > .zero, timing.completionAfter > .zero, timing.progressInterval >= .milliseconds(200) else { throw DownloadIssue.invalidTransfer }
        guard case .verifiedSerial(let serial) = request.session.identity, !serial.isEmpty else { throw DownloadIssue.reselectRequired }
        do { _ = try downloadMetadata(request.entry) } catch { throw DownloadIssue.invalidTransfer }
        return try ledger.append(request)
    }
    public func snapshot() -> DownloadBatchSnapshot {
        var result = ledger.snapshot
        if paused, active == nil, result.items.contains(where: { $0.state == .waiting }) { result.state = .paused }
        return result
    }
    public func report(for id: UUID) -> DownloadReport? { reports[id] }
    public func failureHistory(for id: UUID) -> [DownloadIssue] { history[id] ?? [] }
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
        let pair = AsyncThrowingStream<DownloadEvent, Error>.makeStream()
        do {
            let id = try enqueue(request)
            itemObservers[id] = pair.continuation
            pair.continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { Task { await self?.cancelItem(id) } }
            }
            Task { try? await self.start() }
        } catch { pair.continuation.finish(throwing: error) }
        return pair.stream
    }
    public func start() async throws {
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        guard active == nil, !starting, !ending, ledger.snapshot.unresolvedFailures == 0 else { throw DownloadIssue.busy }
        paused = false
        await advance()
    }
    private func verify(_ request: DownloadRequest) async throws {
        guard !selectionsInvalid else { throw DownloadIssue.reselectRequired }
        let result: DownloadVerification
        do { result = try await source.verify(request) } catch { throw DownloadIssue.stateUnknown }
        switch result {
        case .unchanged: return
        case .changed: selectionsInvalid = true; throw DownloadIssue.reselectRequired
        case .unknown: throw DownloadIssue.stateUnknown
        }
    }
    private func advance() async {
        guard !paused, !selectionsInvalid, active == nil, !ending,
              let item = ledger.items.first(where: { $0.state == .waiting }) else { return }
        let token = UUID()
        active = item.id; attempt = token; starting = true; cancellationRequested = false; terminalStarted = false
        state(item.id, .connecting)
        await publishProgress()
        do {
            try await verify(item.request)
            guard !cancellationRequested, !Task.isCancelled else { throw DownloadIssue.cancelled }
            let transfer = try await source.begin(item.request, attempt: token)
            guard !cancellationRequested, !Task.isCancelled else { throw DownloadIssue.cancelled }
            guard transfer.outcome == .sent else { throw DownloadIssue.sendUnconfirmed }
            let now = await clock.elapsed()
            guard !cancellationRequested else { throw DownloadIssue.cancelled }
            reception = try DownloadReception(request: item.request, directory: directory, at: now, timing: timing)
            starting = false
            state(item.id, .receiving)
            armTimer(token)
            reader = Task { [weak self] in
                do {
                    for try await event in transfer.input { await self?.receive(event, owner: token) }
                    await self?.streamEnded(token)
                } catch { await self?.streamFailed(token, error: error) }
            }
        } catch {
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
                    itemObservers[id]?.yield(.effectiveBytes(received: reception.received, target: reception.target))
                    await publishProgress()
                }
                guard owner == attempt, !ending, !terminalStarted else { return }
                if reception.awaitingCompletion { state(id, .awaitingCompletion) }
                else if reception.completeSignal { state(id, .awaitingWindowEnd) }
                armTimer(owner)
            case .windowEnded(let binding):
                guard binding == owner else { return }
                state(id, .validating); itemObservers[id]?.yield(.validating)
                let copy = try reception.finishWindow(at: now)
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
        terminalStarted = true
        paused = true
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
        let source = self.source
        // Cleanup is an uncancelled barrier; no next request starts before it returns.
        await Task.detached { await source.end(attempt: token) }.value
        let report: DownloadReport
        if pendingCopy != nil {
            state(id, .saved)
            report = planned
        } else if ledger.items.first(where: { $0.id == id })?.state == .cancelled {
            report = DownloadReport(download: .cancelled, retention: RetentionResult(status: .unknown))
        } else { report = planned }
        reports[id] = report
        emit(.report(id, report))
        if let observer = itemObservers.removeValue(forKey: id) { observer.yield(.finished(report)); observer.finish() }
        reception = nil; pendingCopy = nil; active = nil; attempt = nil; ending = false; cancellationRequested = false; terminalStarted = false
        let waiters = closeWaiters; closeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await publishProgress()
        if !paused, !selectionsInvalid { Task { await self.advance() } }
    }
    public func retry(_ id: UUID) async throws {
        guard active == nil, !ending, let item = ledger.items.first(where: { $0.id == id }), item.state == .failed else { throw DownloadIssue.busy }
        try await verify(item.request)
        try ledger.retry(id); reports.removeValue(forKey: id)
        let waiting = ledger.items.filter { $0.state == .waiting }.map(\.id)
        try ledger.reorderWaiting([id] + waiting.filter { $0 != id })
        paused = false; state(id, .waiting); await publishProgress(); await advance()
    }
    public func skip(_ id: UUID) async throws {
        guard active == nil, !ending, let item = ledger.items.first(where: { $0.id == id }), item.state == .failed else { throw DownloadIssue.busy }
        try await verify(item.request)
        try ledger.skip(id); emit(.state(id, .skipped)); paused = false
        await publishProgress(); await advance()
    }
    public func reorderWaiting(_ ids: [UUID]) throws { try ledger.reorderWaiting(ids) }
    public func cancelItem(_ id: UUID) async {
        guard let item = ledger.items.first(where: { $0.id == id }), item.state != .saved else { return }
        if active == id {
            paused = true
            if pendingCopy == nil { cancellationRequested = true; reception?.cancel(); try? ledger.cancel(id); emit(.state(id, .cancelled)) }
            if starting || ending || terminalStarted { await withCheckedContinuation { closeWaiters.append($0) }; return }
            if let token = attempt { await fail(token, issue: .cancelled) }
        } else {
            guard item.state == .waiting || item.state == .failed else { return }
            try? ledger.cancel(id); emit(.state(id, .cancelled)); await publishProgress()
        }
    }
    public func cancel() async { await cancelRemaining() }
    public func cancelRemaining() async {
        paused = true
        for item in ledger.items where item.id != active && (item.state == .waiting || item.state == .failed) {
            try? ledger.cancel(item.id); emit(.state(item.id, .cancelled))
        }
        if let id = active { await cancelItem(id) }
        await publishProgress()
    }
    public func switchImmediately(to id: UUID, confirmed: Bool) async throws -> Bool {
        guard confirmed else { return false } // caller must disclose cancellation/from-zero cost first
        guard ledger.items.first(where: { $0.id == id })?.state == .waiting else { throw DownloadIssue.stateUnknown }
        paused = true
        if let current = active { await cancelItem(current) }
        let waiting = ledger.items.filter { $0.state == .waiting }.map(\.id)
        try ledger.reorderWaiting([id] + waiting.filter { $0 != id })
        try await start(); return true
    }
    public func updateRetention(for id: UUID, result: RetentionResult) throws {
        guard let old = reports[id], case .saved = old.download else { throw DownloadIssue.stateUnknown }
        var observations = old.retention.observations
        for observation in result.observations where !observations.contains(observation) { observations.append(observation) }
        let updated = DownloadReport(download: old.download, retention: RetentionResult(status: result.status, observations: observations))
        reports[id] = updated; emit(.report(id, updated))
        if result.status != .present { paused = true }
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
        for observer in itemObservers.values { observer.finish() }; itemObservers.removeAll()
    }
}
