import Foundation
import Testing
import KoeDownload
import KoeSession
import KoeTestSupport
@testable import KoeProbeCore

// All readiness is signalled through continuations/events, not yield countdowns.
private actor WallClock: DownloadClock {
    var value: Duration = .seconds(2)
    let tick: Duration
    var sleepers: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    init(tick: Duration = .zero) { self.tick = tick }
    func elapsed() -> Duration { let sample = value; value += tick; return sample }
    func advance(_ delta: Duration) {
        value += delta
        for id in sleepers.filter({ $0.value.0 <= value }).map(\.key) { sleepers.removeValue(forKey: id)?.1.resume() }
    }
    func sleep(until deadline: Duration) async throws {
        if value >= deadline { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { waiter.resume(throwing: CancellationError()) }
                else { sleepers[id] = (deadline,waiter) }
            }
        } onCancel: { Task { await self.cancelSleeper(id) } }
    }
    private func cancelSleeper(_ id: UUID) { sleepers.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
}
private actor WallGate {
    var entered = false
    var released = false
    var arrivals: [CheckedContinuation<Void,Never>] = []
    var waiters: [CheckedContinuation<Void,Never>] = []
    func enter() async {
        entered = true
        let observers = arrivals; arrivals = []; for observer in observers { observer.resume() }
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func waitUntilEntered() async { if !entered { await withCheckedContinuation { arrivals.append($0) } } }
    func release() { released = true; let waiting = waiters; waiters = []; for waiter in waiting { waiter.resume() } }
}
private actor WallSource: DownloadSource {
    let clock: WallClock
    let closeGate: WallGate?
    var failures: Int
    var sends = 0
    var ended: Set<UUID> = []
    init(clock: WallClock, failures: Int = 0, closeGate: WallGate? = nil) {
        self.clock = clock; self.failures = failures; self.closeGate = closeGate
    }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        sends += 1; await clock.advance(.seconds(1))
        let stream = AsyncThrowingStream<DownloadInput,any Error>.makeStream()
        if failures > 0 { failures -= 1; stream.continuation.finish(throwing: DownloadIssue.invalidTransfer) }
        else {
            let vector = try #require(probeBatchContract().downloads.first { $0.id == "normal" })
            for hex in vector.notifications { stream.continuation.yield(.bytes(attempt: attempt,try SyntheticHex.decode(hex))) }
            stream.continuation.yield(.windowEnded(attempt: attempt)); stream.continuation.finish()
        }
        return DownloadTransferStart(outcome: .sent,input: stream.stream)
    }
    func end(attempt: UUID) async {
        guard ended.insert(attempt).inserted else { return }
        if let closeGate { await closeGate.enter() }
        await clock.advance(.seconds(1))
    }
}
private actor WallAuditor: ProbeCardAuditing {
    let clock: WallClock
    var reads: [ProbeAuditScript]
    var reconnects: [ProbeAuditScript]
    var nextReconnectGate: WallGate?
    init(clock: WallClock, reads: [ProbeAuditScript], reconnects: [ProbeAuditScript]) {
        self.clock = clock; self.reads = reads; self.reconnects = reconnects
    }
    func snapshot() async throws -> ListSnapshot {
        await clock.advance(.seconds(1))
        guard !reads.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reads.removeFirst() { case .value(let list): return list; case .failure: throw ProbeBatchIssue.auditUnavailable }
    }
    func holdNextReconnect(_ gate: WallGate) { nextReconnectGate = gate }
    func reconnectAndSnapshot() async throws -> ListSnapshot {
        if let gate = nextReconnectGate { nextReconnectGate = nil; await gate.enter() }
        await clock.advance(.seconds(1))
        guard !reconnects.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reconnects.removeFirst() { case .value(let list): return list; case .failure: throw ProbeBatchIssue.auditUnavailable }
    }
}
private func wallRows(_ batch: ProbeBatchCoordinator) async -> [ProbeTimingInterval] {
    await batch.timings.records().filter { $0.scope == .batch && $0.phase == .batchEndToEnd }
}
private func assertWallMatchesSnapshot(_ batch: ProbeBatchCoordinator, expectedEnd: Duration? = nil) async throws {
    let snapshot = await batch.snapshot(), rows = await wallRows(batch)
    #expect(rows.count == 1)
    let wall = try #require(rows.first)
    #expect(wall.began == snapshot.beganAt && wall.ended == snapshot.endedAt)
    if let expectedEnd { #expect(wall.ended == expectedEnd) }
    let report = snapshot.timingReport(intervals: await batch.timings.records(),transfers: await batch.timings.transferRecords(),attemptItems: await batch.timings.attempts())
    #expect(report.batch.rates.endToEndBytesPerSecond == snapshot.endToEndBytesPerSecond)
    let duration = (wall.ended-wall.began).components
    let seconds = Double(duration.seconds)+Double(duration.attoseconds)/1e18
    let saved = snapshot.progress.items.filter { $0.state == .saved }.reduce(UInt64(0)) { $0+$1.received }
    let expected = saved > 0 && seconds > 0 ? Double(saved)/seconds : nil
    #expect(snapshot.endToEndBytesPerSecond == expected)
    let view = ProbeTimingPresentation(report: report)
    #expect(!view.notes.contains { $0.contains("墙钟边界未测") })
    #expect(view.stageLines.filter { $0.contains("整批端到端：已测") }.count == 1)
}

@Suite(.timeLimit(.minutes(1))) struct ProbeBatchWallClockRecoveryTests {
    @Test func pauseRetryCompletesWithOneWallAndPreservesPauseAndFailureHistory() async throws {
        let clock = WallClock(), source = WallSource(clock: clock,failures: 1)
        let list = probeBatchList([probeBatchEntry(1)])
        let auditor = WallAuditor(clock: clock,reads: [.value(list),.value(list),.value(list)],reconnects: [.value(list)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source,auditor: auditor,directory: try DownloadDirectory(root: root),clock: clock)
        try await batch.timings.record(.init(scope: .batch,phase: .discovery,began: .zero,ended: .seconds(1)))
        try await batch.start(requests: probeBatchRequests(list),baseline: list); await batch.waitUntilSettled()
        #expect(await batch.snapshot().state == .paused(.downloadFailed))
        #expect(await batch.snapshot().endedAt == .seconds(5)) // provisional, not an authoritative wall
        #expect(await wallRows(batch).isEmpty)
        await clock.advance(.seconds(5)); try await batch.retryCurrentDownload(); await batch.waitUntilSettled()
        #expect(await batch.snapshot().state == .completed)
        try await assertWallMatchesSnapshot(batch,expectedEnd: .seconds(15))
        let snapshot = await batch.snapshot()
        #expect(snapshot.endToEndBytesPerSecond == 73.0 / 13.0)
        #expect(snapshot.progress.failureHistory == 1)
        let id = try #require(snapshot.progress.items.first?.id)
        #expect(await batch.history(for: id).contains { if case .failed = $0.report.download { true } else { false } })
        let records = await batch.timings.records()
        #expect(records.contains { $0.phase == .manualPause && $0.began == .seconds(5) && $0.ended == .seconds(10) })
        #expect(records.filter { $0.phase == .discovery }.count == 1)
        let view = ProbeTimingPresentation(report: snapshot.timingReport(intervals: records,transfers: []))
        #expect(view.stageLines.first?.contains("批前准备") == true)
    }

    @Test(arguments: [1,2])
    func skipClosesPartialBatchAtTheActualTerminalBoundary(count: Int) async throws {
        let clock = WallClock(), source = WallSource(clock: clock,failures: 1)
        let list = probeBatchList((1...count).map(probeBatchEntry))
        let auditor = WallAuditor(clock: clock,reads: Array(repeating:.value(list),count:count == 1 ? 2 : 4),
                                  reconnects:count == 1 ? [] : [.value(list)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source,auditor: auditor,directory: try DownloadDirectory(root: root),clock: clock)
        try await batch.start(requests: probeBatchRequests(list),baseline: list); await batch.waitUntilSettled()
        #expect(await wallRows(batch).isEmpty)
        await clock.advance(.seconds(5)); try await batch.skipFailedAndContinue(); await batch.waitUntilSettled()
        let snapshot = await batch.snapshot()
        #expect(snapshot.state == .partial && snapshot.progress.skippedCount == 1 && snapshot.progress.failureHistory == 1)
        try await assertWallMatchesSnapshot(batch,expectedEnd: .seconds(count == 1 ? 11 : 16))
        #expect(await source.sends == count)
        if count == 1 { #expect(snapshot.progress.fraction == nil && snapshot.endToEndBytesPerSecond == nil) }
        else { #expect(snapshot.endToEndBytesPerSecond == 73.0/14.0) }
    }

    @Test(arguments: [false,true])
    func finalRetentionRecheckAndResumeHaveOneWallAndKeepPostBoundaryAcknowledgementSeparate(skipFirst: Bool) async throws {
        let clock = WallClock(), source = WallSource(clock: clock,failures:skipFirst ? 1 : 0)
        let list = probeBatchList((1...(skipFirst ? 2 : 1)).map(probeBatchEntry))
        let reads: [ProbeAuditScript] = skipFirst ? [.value(list),.value(list),.value(list),.failure,.value(list)] : [.value(list),.failure,.value(list)]
        let auditor = WallAuditor(clock: clock,reads:reads,reconnects:[.failure,.value(list)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source,auditor: auditor,directory: try DownloadDirectory(root: root),clock: clock)
        try await batch.start(requests: probeBatchRequests(list),baseline: list); await batch.waitUntilSettled()
        if skipFirst {
            await clock.advance(.seconds(5)); try await batch.skipFailedAndContinue(); await batch.waitUntilSettled()
        }
        let original = try #require(await batch.reports().last)
        #expect(original.report.retention.status == .unknown)
        #expect(await wallRows(batch).isEmpty)
        await clock.advance(.seconds(5)); try await batch.recheckRetention(for: original.id)
        #expect(await batch.snapshot().state == .paused(.awaitingUserResume))
        #expect(await batch.snapshot().endedAt == .seconds(skipFirst ? 23 : 14))
        #expect(await wallRows(batch).isEmpty)
        let pending = await batch.snapshot()
        let pendingView = ProbeTimingPresentation(report: pending.timingReport(intervals: await batch.timings.records(),transfers: []))
        #expect(pendingView.sections[0].rateLines[2] == "端到端：未测或不可计算")
        #expect(pendingView.notes.contains { $0.contains("临时观测") })
        let checked = try #require(await batch.reports().last)
        #expect(checked.report.download == original.report.download && checked.report.retention.status == .present)
        await clock.advance(.seconds(9)); try await batch.resumeAfterAudit(); await batch.waitUntilSettled()
        let terminal: ProbeBatchState = skipFirst ? .partial : .completed
        let retentionEnd = Duration.seconds(skipFirst ? 23 : 14)
        #expect(await batch.snapshot().state == terminal)
        try await assertWallMatchesSnapshot(batch,expectedEnd:retentionEnd)
        #expect(await batch.snapshot().endToEndBytesPerSecond == 73.0/(skipFirst ? 21.0 : 12.0))
        #expect(await source.sends == (skipFirst ? 2 : 1))
        let records = await batch.timings.records()
        #expect(records.contains { $0.phase == .manualPause && $0.began == .seconds(skipFirst ? 16 : 7) && $0.ended == .seconds(skipFirst ? 21 : 12) })
        #expect(records.contains { $0.phase == .manualPause && $0.began == retentionEnd && $0.ended == .seconds(skipFirst ? 32 : 23) })
        let view = ProbeTimingPresentation(report: await batch.snapshot().timingReport(intervals: records,transfers: []))
        #expect(view.stageLines.contains { $0.contains("批后人工确认（不计入批内）") })
        await clock.advance(.seconds(10)); await batch.cancel()
        #expect(await batch.snapshot().state == terminal)
        try await assertWallMatchesSnapshot(batch,expectedEnd:retentionEnd)
    }

    @Test func pausedCancellationRecordsItsOwnFinalWallOnce() async throws {
        let clock = WallClock(), source = WallSource(clock: clock,failures:1)
        let list = probeBatchList([probeBatchEntry(1)])
        let auditor = WallAuditor(clock:clock,reads:[.value(list)],reconnects:[])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        try await batch.start(requests:probeBatchRequests(list),baseline:list); await batch.waitUntilSettled()
        #expect(await wallRows(batch).isEmpty)
        await clock.advance(.seconds(5)); await batch.cancel()
        #expect(await batch.snapshot().state == .cancelled)
        try await assertWallMatchesSnapshot(batch,expectedEnd:.seconds(10))
        let final = await batch.snapshot()
        await clock.advance(.seconds(10)); await batch.cancel()
        #expect(await batch.snapshot().endedAt == final.endedAt)
        #expect(await wallRows(batch).count == 1)
        #expect(await batch.timings.records().contains { $0.phase == .manualPause && $0.began == .seconds(5) && $0.ended == .seconds(10) })
    }

    @Test func concurrentRunningCancellationWaitsForCloseAndCannotRaceTwoTerminalEndpoints() async throws {
        let clock = WallClock(tick:.milliseconds(1)), gate = WallGate()
        let source = WallSource(clock:clock,closeGate:gate)
        let list = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)])
        let auditor = WallAuditor(clock:clock,reads:[.value(list)],reconnects:[])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        let events = await batch.updates()
        let cancellationAnnounced = Task {
            for await event in events { if case .state(.cancelled) = event { return } }
        }
        defer { cancellationAnnounced.cancel() }
        try await batch.start(requests:probeBatchRequests(list),baseline:list)
        await gate.waitUntilEntered()
        let first = Task { await batch.cancel() }, second = Task { await batch.cancel() }
        await cancellationAnnounced.value
        #expect(await wallRows(batch).isEmpty)
        #expect(await batch.snapshot().endedAt == nil)
        await clock.advance(.seconds(4)); await gate.release()
        await first.value; await second.value; await batch.waitUntilSettled()
        let snapshot = await batch.snapshot()
        #expect(snapshot.state == .cancelled)
        #expect(await source.sends == 1)
        #expect(snapshot.progress.completedCount == 1 && snapshot.progress.cancelledCount == 1)
        try await assertWallMatchesSnapshot(batch)
        let copy = try #require(snapshot.reports.first?.report.download)
        if case .saved(let saved) = copy { #expect(FileManager.default.fileExists(atPath:saved.location.path)) }
        else { Issue.record("cancellation erased a validated synthetic copy") }
        let ended = snapshot.endedAt
        await clock.advance(.seconds(4)); await batch.cancel()
        #expect(await batch.snapshot().endedAt == ended)
        #expect(await wallRows(batch).count == 1)
    }

    @Test func cancellationDuringPausedRetentionControlDrainsBeforeTheOnlyWallIsPublished() async throws {
        let clock = WallClock(), gate = WallGate()
        let sharedSource = WallSource(clock:clock)
        let list = probeBatchList([probeBatchEntry(1)])
        let auditor = WallAuditor(clock:clock,reads:[.value(list),.failure,.value(list)],reconnects:[.failure,.value(list)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:sharedSource,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        try await batch.start(requests:probeBatchRequests(list),baseline:list); await batch.waitUntilSettled()
        let id = try #require(await batch.reports().first?.id)
        await clock.advance(.seconds(5)); await auditor.holdNextReconnect(gate)
        let control = Task { try await batch.recheckRetention(for:id) }
        await gate.waitUntilEntered()
        let events = await batch.updates()
        let announced = Task { for await event in events { if case .state(.cancelled) = event { return } } }
        defer { announced.cancel() }
        let cancel = Task { await batch.cancel() }
        await announced.value
        #expect(await batch.snapshot().endedAt == nil)
        #expect(await wallRows(batch).isEmpty)
        await clock.advance(.seconds(4)); await gate.release()
        _ = await control.result; await cancel.value
        #expect(await batch.snapshot().state == .cancelled)
        #expect(await sharedSource.sends == 1)
        try await assertWallMatchesSnapshot(batch,expectedEnd:.seconds(18))
        let report = try #require(await batch.reports().first)
        if case .saved(let copy) = report.report.download { #expect(FileManager.default.fileExists(atPath:copy.location.path)) }
        else { Issue.record("paused control cancellation erased its saved copy") }
    }
}
