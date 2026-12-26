import Foundation
import Testing
import KoeDownload
import KoeSession
import KoeTestSupport
@testable import KoeProbeCore

private actor SettlementGate {
    var entered = false, released = false
    var arrivals: [CheckedContinuation<Void,Never>] = []
    var blocked: [CheckedContinuation<Void,Never>] = []
    func enter() async {
        entered = true; let waiting = arrivals; arrivals = []; for waiter in waiting { waiter.resume() }
        if !released { await withCheckedContinuation { blocked.append($0) } }
    }
    func waitForEntry() async { if !entered { await withCheckedContinuation { arrivals.append($0) } } }
    func release() { released = true; let waiting = blocked; blocked = []; for waiter in waiting { waiter.resume() } }
}
private actor SettlementClock: DownloadClock {
    var value: Duration = .seconds(2)
    weak var batch: ProbeBatchCoordinator?
    var pauseGate: SettlementGate?, finalGate: SettlementGate?
    var sleeps: [UUID:(Duration,CheckedContinuation<Void,any Error>)] = [:]
    func attach(_ batch: ProbeBatchCoordinator, pause: SettlementGate? = nil, final: SettlementGate? = nil) {
        self.batch = batch; pauseGate = pause; finalGate = final
    }
    func armPause(_ gate: SettlementGate) { pauseGate = gate }
    func elapsed() async -> Duration {
        let sampled = value
        if !Task.isCancelled, let batch {
            let observed = await batch.snapshot()
            if case .paused = observed.state, let gate = pauseGate {
                pauseGate = nil; await gate.enter()
            }
            if observed.state == .cancelled, observed.progress.cancelledCount > 0, let gate = finalGate {
                finalGate = nil; await gate.enter()
            }
        }
        return sampled
    }
    func advance(_ delta: Duration) {
        value += delta
        for id in sleeps.filter({ $0.value.0 <= value }).map(\.key) { sleeps.removeValue(forKey:id)?.1.resume() }
    }
    func sleep(until deadline: Duration) async throws {
        if value >= deadline { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void,any Error>) in
                if Task.isCancelled { waiter.resume(throwing:CancellationError()) }
                else { sleeps[id] = (deadline,waiter) }
            }
        } onCancel: { Task { await self.cancelSleep(id) } }
    }
    private func cancelSleep(_ id: UUID) { sleeps.removeValue(forKey:id)?.1.resume(throwing:CancellationError()) }
}
private actor SettlementSource: DownloadSource {
    let clock: SettlementClock, closeGate: SettlementGate?
    var sends = 0, ended: Set<UUID> = []
    init(clock: SettlementClock, close: SettlementGate? = nil) { self.clock = clock; closeGate = close }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        sends += 1; await clock.advance(.seconds(1))
        let stream = AsyncThrowingStream<DownloadInput,any Error>.makeStream()
        let vector = try #require(probeBatchContract().downloads.first { $0.id == "normal" })
        for hex in vector.notifications { stream.continuation.yield(.bytes(attempt:attempt,try SyntheticHex.decode(hex))) }
        stream.continuation.yield(.windowEnded(attempt:attempt));stream.continuation.finish()
        return DownloadTransferStart(outcome:.sent,input:stream.stream)
    }
    func end(attempt: UUID) async {
        guard ended.insert(attempt).inserted else { return }
        if let closeGate { await closeGate.enter() }
        await clock.advance(.seconds(1))
    }
}
private actor SettlementAuditor: ProbeCardAuditing {
    let clock: SettlementClock
    var reads: [ProbeAuditScript], reconnects: [ProbeAuditScript]
    var nextGate: SettlementGate?
    init(clock: SettlementClock, reads: [ProbeAuditScript], reconnects: [ProbeAuditScript]) {
        self.clock = clock;self.reads = reads;self.reconnects = reconnects
    }
    func snapshot() async throws -> ListSnapshot {
        await clock.advance(.seconds(1));guard !reads.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reads.removeFirst() { case .value(let value):return value;case .failure:throw ProbeBatchIssue.auditUnavailable }
    }
    func holdReconnect(_ gate: SettlementGate) { nextGate = gate }
    func reconnectAndSnapshot() async throws -> ListSnapshot {
        if let gate = nextGate { nextGate = nil;await gate.enter() }
        await clock.advance(.seconds(1));guard !reconnects.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reconnects.removeFirst() { case .value(let value):return value;case .failure:throw ProbeBatchIssue.auditUnavailable }
    }
}
@MainActor private final class SettlementReturn {
    var started = false
    var returned: ProbeBatchSnapshot?
    var controlIssue: ProbeBatchIssue?
    var arrivals: [CheckedContinuation<Void,Never>] = []
    func markStarted() { started = true;let waiting = arrivals;arrivals = [];for waiter in waiting { waiter.resume() } }
    func waitForStart() async { if !started { await withCheckedContinuation { arrivals.append($0) } } }
}
private func assertCancellationSettled(_ batch: ProbeBatchCoordinator, expectedCancelled: Int) async throws {
    let snapshot = await batch.snapshot()
    #expect(snapshot.state == .cancelled && snapshot.progress.cancelledCount == expectedCancelled)
    let end = try #require(snapshot.endedAt)
    let walls = await batch.timings.records().filter { $0.scope == .batch && $0.phase == .batchEndToEnd }
    #expect(walls.count == 1 && walls.first?.ended == end && walls.first?.began == snapshot.beganAt)
    let report = snapshot.timingReport(intervals:await batch.timings.records(),transfers:await batch.timings.transferRecords())
    #expect(report.batch.rates.endToEndBytesPerSecond == snapshot.endToEndBytesPerSecond)
    if snapshot.progress.completedCount > 0 { #expect(snapshot.endToEndBytesPerSecond != nil) }
}
@Suite(.timeLimit(.minutes(1))) @MainActor struct ProbeBatchCancellationSettlementTests {
    @Test func cancellationStartingWhileWorkerWaitIsSuspendedMustBeIncluded() async throws {
        let clock = SettlementClock(), close = SettlementGate(), final = SettlementGate()
        let list = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)])
        let source = SettlementSource(clock:clock,close:close)
        let auditor = SettlementAuditor(clock:clock,reads:[.value(list)],reconnects:[])
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        await clock.attach(batch,final:final)
        let stream = await batch.updates()
        let announced = Task { for await event in stream { if case .state(.cancelled) = event { return } } }
        defer { announced.cancel() }
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await close.waitForEntry()
        let probe = SettlementReturn()
        let waiter = Task { @MainActor in
            probe.markStarted();await batch.waitUntilSettled();probe.returned = await batch.snapshot()
        }
        await probe.waitForStart()
        #expect(await batch.snapshot().state == .running)
        let cancel = Task { await batch.cancel() }
        await announced.value;await close.release();await final.waitForEntry()
        let pending = await batch.snapshot()
        #expect(pending.state == .cancelled && pending.endedAt == nil)
        #expect(await batch.timings.records().filter { $0.phase == .batchEndToEnd }.isEmpty)
        #expect(probe.returned == nil)
        await final.release();await waiter.value;await cancel.value
        #expect(probe.returned?.endedAt != nil && probe.returned?.progress.cancelledCount == 1)
        try await assertCancellationSettled(batch,expectedCancelled:1)
        #expect(await source.sends == 1)
    }

    @Test func pausedAuditControlCancellationReturnsCancelledAndSettlementWaitsForCleanup() async throws {
        let clock = SettlementClock(), audit = SettlementGate(), final = SettlementGate()
        let list = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)])
        let source = SettlementSource(clock:clock)
        let auditor = SettlementAuditor(clock:clock,reads:[.value(list),.failure,.value(list)],reconnects:[.failure,.value(list)])
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        await clock.attach(batch,final:final)
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await batch.waitUntilSettled()
        let original = try #require(await batch.reports().first)
        await auditor.holdReconnect(audit)
        let probe = SettlementReturn()
        let operation = Task { @MainActor in
            do { try await batch.recheckRetention(for:original.id) }
            catch { probe.controlIssue = error as? ProbeBatchIssue }
            probe.markStarted();await batch.waitUntilSettled();probe.returned = await batch.snapshot()
        }
        await audit.waitForEntry()
        let events = await batch.updates()
        let announced = Task { for await event in events { if case .state(.cancelled) = event { return } } }
        defer { announced.cancel() }
        let cancel = Task { await batch.cancel() }
        await announced.value;await audit.release();await probe.waitForStart();await final.waitForEntry()
        #expect(await batch.snapshot().endedAt == nil)
        #expect(await batch.timings.records().filter { $0.phase == .batchEndToEnd }.isEmpty)
        #expect(probe.returned == nil)
        await final.release();await operation.value;await cancel.value
        #expect(probe.controlIssue == .cancelled)
        #expect(probe.returned?.endedAt != nil && probe.returned?.progress.cancelledCount == 1)
        try await assertCancellationSettled(batch,expectedCancelled:1)
        #expect(await source.sends == 1)
        let last = try #require(await batch.reports().first)
        #expect(last.report.download == original.report.download)
    }

    @Test func controlWithoutCancellationIsAlsoPartOfSettlement() async throws {
        let clock = SettlementClock(), audit = SettlementGate()
        let list = probeBatchList([probeBatchEntry(1)])
        let source = SettlementSource(clock:clock)
        let auditor = SettlementAuditor(clock:clock,reads:[.value(list),.failure,.value(list)],reconnects:[.failure,.value(list)])
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        await clock.attach(batch)
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await batch.waitUntilSettled()
        let id = try #require(await batch.reports().first?.id)
        await auditor.holdReconnect(audit)
        let control = Task { try await batch.recheckRetention(for:id) };await audit.waitForEntry()
        let probe = SettlementReturn()
        let waiter = Task { @MainActor in probe.markStarted();await batch.waitUntilSettled();probe.returned = await batch.snapshot() }
        await probe.waitForStart()
        #expect(await batch.snapshot().state == .paused(.auditUnavailable))
        #expect(await batch.timings.records().filter { $0.phase == .batchEndToEnd }.isEmpty)
        #expect(probe.returned == nil)
        await audit.release();try await control.value;await waiter.value
        #expect(probe.returned?.state == .paused(.awaitingUserResume))
        await batch.cancel()
    }

    @Test func suspendedPauseTailCannotOverwritePendingCancellationEndpointOrProgress() async throws {
        let clock = SettlementClock(), pause = SettlementGate(), final = SettlementGate()
        let list = probeBatchList([probeBatchEntry(1)])
        let source = SettlementSource(clock:clock)
        let auditor = SettlementAuditor(clock:clock,reads:[.failure],reconnects:[])
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        await clock.attach(batch,pause:pause,final:final)
        let events = await batch.updates()
        let progress = Task { () -> [ProbeBatchSnapshot] in
            var invalid: [ProbeBatchSnapshot] = []
            for await event in events {
                if case .progress(let value) = event, value.state == .cancelled {
                    if value.progress.cancelledCount == 0 && value.endedAt != nil { invalid.append(value) }
                    if value.progress.cancelledCount == 1 && value.endedAt != nil { return invalid }
                }
            }
            return invalid
        }
        defer { progress.cancel() }
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await pause.waitForEntry()
        await clock.advance(.seconds(10))
        let stateEvents = await batch.updates()
        let announced = Task { for await event in stateEvents { if case .state(.cancelled) = event { return } } }
        defer { announced.cancel() }
        let cancel = Task { await batch.cancel() }
        await announced.value
        // The worker is still suspended in its pause-tail sample after cancel
        // has cleared endedAt; delivering that older sample must not restore it.
        await pause.release();await final.waitForEntry()
        #expect(await batch.snapshot().state == .cancelled)
        #expect(await batch.snapshot().endedAt == nil)
        await final.release();await cancel.value;await batch.waitUntilSettled()
        #expect(await progress.value.isEmpty)
        try await assertCancellationSettled(batch,expectedCancelled:1)
        let pausesBefore = await batch.timings.records().filter { $0.phase == .manualPause }.count
        await clock.advance(.seconds(5));await batch.cancel()
        #expect(await batch.timings.records().filter { $0.phase == .manualPause }.count == pausesBefore)
        #expect(await source.sends == 0)
    }

    @Test func settlementRecapturesTheWorkerLaunchedByAnInFlightRetryControl() async throws {
        let clock = SettlementClock(), controlGate = SettlementGate(), close = SettlementGate()
        let list = probeBatchList([probeBatchEntry(1)])
        let source = SettlementSource(clock:clock,close:close)
        let auditor = SettlementAuditor(clock:clock,reads:[.failure,.value(list),.value(list)],reconnects:[.value(list)])
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        await clock.attach(batch)
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await batch.waitUntilSettled()
        await clock.armPause(controlGate)
        let retry = Task { try await batch.retryCurrentDownload() };await controlGate.waitForEntry()
        let probe = SettlementReturn()
        let waiter = Task { @MainActor in probe.markStarted();await batch.waitUntilSettled();probe.returned = await batch.snapshot() }
        await probe.waitForStart()
        #expect(await batch.snapshot().state == .paused(.auditUnavailable))
        await controlGate.release();try await retry.value;await close.waitForEntry()
        #expect(await batch.snapshot().state == .running)
        #expect(await batch.timings.records().filter { $0.phase == .batchEndToEnd }.isEmpty)
        #expect(probe.returned == nil)
        await close.release();await waiter.value
        #expect(probe.returned?.state == .completed && probe.returned?.progress.completedCount == 1)
        #expect(await source.sends == 1)
    }
}
