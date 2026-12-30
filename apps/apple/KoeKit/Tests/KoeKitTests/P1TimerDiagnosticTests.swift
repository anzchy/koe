import Foundation
import Testing
import KoeDownload
import KoeTestSupport

// Controls for issue #60. They describe behaviour that is already correct, so
// they are expected to pass; none of them is a reproduction of the CI failure.
@Suite struct P1TimerDiagnosticTests {
    @Test func timerRegisteredBeforeAdvanceWakesAndReportsOnce() async throws {
        let fixture = try await TimerDiagnosticFixture()
        try await fixture.queue.start()
        try await fixture.waitUntilSleeping(until: .seconds(10))
        #expect(fixture.recorder.progress(deadline: .seconds(10)) == .sleeping)
        #expect(fixture.observed.originalStage(deadline: .seconds(10)) == .sleeping)
        try await fixture.clock.advance(to: .seconds(10))
        try await fixture.waitForReport()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        #expect(fixture.recorder.progress(deadline: .seconds(10)) == .reportObserved)
        #expect(await fixture.source.endedAttempts().count == 1)
        await fixture.finish()
    }

    @Test func advanceBeforeTimerRegistrationStillWakesIt() async throws {
        let gate = TimerDiagnosticGate()
        let fixture = try await TimerDiagnosticFixture(gate: gate)
        try await fixture.queue.start()
        try await downloadEventually { await gate.arrivals() == 1 }
        // The queue has asked to sleep, but the clock has not seen it yet.
        #expect(await fixture.clock.sleepingDeadlines().isEmpty)
        try await fixture.clock.advance(to: .seconds(10))
        #expect(await fixture.queue.failureHistory(for: fixture.id).isEmpty)
        #expect(fixture.observed.originalStage(deadline: .seconds(10)) == .timerNotAtClock)
        await gate.open()
        try await fixture.waitForReport()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        #expect(fixture.recorder.progress(deadline: .seconds(10)) == .reportObserved)
        await fixture.finish()
    }

    @Test func ninthSecondIsQuietAndTenthFailsExactlyOnce() async throws {
        let fixture = try await TimerDiagnosticFixture()
        try await fixture.queue.start()
        try await fixture.waitUntilSleeping(until: .seconds(10))
        try await fixture.clock.advance(to: .seconds(9))
        await fixture.queue.checkDeadline() // the real check, run at nine seconds
        #expect(await fixture.queue.failureHistory(for: fixture.id).isEmpty)
        #expect(await fixture.queue.report(for: fixture.id) == nil)
        #expect(await fixture.state() == .receiving)
        #expect(await fixture.clock.sleepingDeadlines() == [.seconds(10)])
        try await fixture.clock.advance(to: .seconds(10))
        try await fixture.waitForReport()
        await fixture.queue.checkDeadline()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        #expect(await fixture.source.attempts().count == 1)
        #expect(await fixture.source.endedAttempts().count == 1)
        await fixture.finish()
    }

    @Test func newByteMovesTheDeadline() async throws {
        let fixture = try await TimerDiagnosticFixture()
        try await fixture.queue.start()
        let token = await fixture.source.attempts()[0]
        try await fixture.waitUntilSleeping(until: .seconds(10))
        try await fixture.clock.advance(to: .seconds(9))
        await fixture.source.send(try downloadSizeFrame() + downloadDataFrame(Data([79]), end: 1), on: token)
        try await fixture.waitUntilOnlyTimer(is: .seconds(19), notAt: .seconds(10))
        #expect(await fixture.received() == 1)
        for second in [10, 18] {
            try await fixture.clock.advance(to: .seconds(second))
            await fixture.queue.checkDeadline()
            #expect(await fixture.queue.failureHistory(for: fixture.id).isEmpty)
        }
        #expect(await fixture.clock.sleepingDeadlines().contains(.seconds(19)))
        try await fixture.clock.advance(to: .seconds(19))
        try await fixture.waitForReport()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        await fixture.finish()
    }

    @Test func repeatedByteDoesNotMoveTheDeadline() async throws {
        let fixture = try await TimerDiagnosticFixture(), recorder = fixture.recorder
        try await fixture.queue.start()
        let token = await fixture.source.attempts()[0]
        let byte = try downloadDataFrame(Data([79]), end: 1)
        await fixture.source.send(try downloadSizeFrame() + byte, on: token)
        // Armed once by start and once more after the first byte.
        try await downloadEventually { recorder.count(.sleepEntered, logical: .seconds(10)) == 2 }
        try await fixture.clock.advance(to: .seconds(9))
        await fixture.source.send(byte, on: token)
        // The third arming proves the repeated byte was really processed.
        try await downloadEventually { recorder.count(.sleepEntered, logical: .seconds(10)) == 3 }
        #expect(recorder.count(.sleepEntered, logical: .seconds(19)) == 0)
        #expect(await fixture.received() == 1)
        #expect(await fixture.queue.failureHistory(for: fixture.id).isEmpty)
        try await fixture.clock.advance(to: .seconds(10))
        try await fixture.waitForReport()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        await fixture.finish()
    }

    // `true` makes the first attempt's cancelled timer wake normally anyway.
    @Test(arguments: [false, true])
    func timerOfAnEarlierAttemptNeverFailsTheRetry(oldTimerStillWakes: Bool) async throws {
        let fixture = try await TimerDiagnosticFixture(ignoresCancellation: oldTimerStillWakes), recorder = fixture.recorder
        try await fixture.queue.start()
        try await fixture.waitUntilSleeping(until: .seconds(10))
        try await fixture.clock.advance(to: .seconds(5))
        await fixture.source.fail(on: fixture.source.attempts()[0])
        try await downloadEventually { await fixture.queue.report(for: fixture.id) != nil }
        try await fixture.queue.retry(fixture.id)
        #expect(await fixture.source.attempts().count == 2)
        try await fixture.waitUntilSleeping(until: .seconds(15))
        if !oldTimerStillWakes { try await downloadEventually { recorder.count(.sleepCancelled, logical: .seconds(10)) == 1 } }
        try await fixture.clock.advance(to: .seconds(10))
        if oldTimerStillWakes { try await downloadEventually { recorder.count(.sleepReturned, logical: .seconds(10)) == 1 } }
        await fixture.queue.checkDeadline()
        #expect(recorder.count(.sleepReturned, logical: .seconds(10)) == (oldTimerStillWakes ? 1 : 0))
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.invalidTransfer])
        #expect(await fixture.state() == .receiving)
        try await fixture.clock.advance(to: .seconds(15))
        try await fixture.waitForReport()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.invalidTransfer, .stalled])
        #expect(await fixture.source.attempts().count == 2)
        await fixture.finish()
        try await fixture.clock.advance(to: .seconds(60)) // release any progress sleep that ignored cancellation
    }

    @Test func completeBytesWithoutASignalFailAtTheFifthSecond() async throws {
        let fixture = try await TimerDiagnosticFixture()
        try await fixture.queue.start()
        let token = await fixture.source.attempts()[0]
        try await fixture.clock.advance(to: .seconds(2))
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await fixture.source.send(try downloadSizeFrame() + downloadDataFrame(raw, end: 73), on: token)
        try await fixture.waitUntilOnlyTimer(is: .seconds(7), notAt: .seconds(10))
        #expect(await fixture.state() == .awaitingCompletion)
        try await fixture.clock.advance(to: .milliseconds(6_999))
        await fixture.queue.checkDeadline()
        #expect(await fixture.queue.failureHistory(for: fixture.id).isEmpty)
        try await fixture.clock.advance(to: .seconds(7))
        try await fixture.waitForReport()
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.completionTimeout])
        await fixture.finish()
    }

    @Test func timelySignalDisarmsTheFiveSecondTimer() async throws {
        let fixture = try await TimerDiagnosticFixture(), recorder = fixture.recorder
        try await fixture.queue.start()
        let token = await fixture.source.attempts()[0]
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await fixture.source.send(try downloadSizeFrame() + downloadDataFrame(raw, end: 73), on: token)
        try await fixture.waitUntilOnlyTimer(is: .seconds(5), notAt: .seconds(10))
        try await fixture.clock.advance(to: .seconds(4))
        await fixture.source.send(try downloadDoneFrame(), on: token)
        try await downloadEventually { recorder.count(.sleepCancelled, logical: .seconds(5)) == 1 }
        #expect(await fixture.state() == .awaitingWindowEnd)
        try await fixture.clock.advance(to: .seconds(20))
        await fixture.queue.checkDeadline()
        #expect(recorder.count(.sleepReturned, logical: .seconds(5)) == 0)
        #expect(await fixture.queue.failureHistory(for: fixture.id).isEmpty)
        await fixture.source.finish(on: token)
        try await fixture.waitForReport()
        #expect(await fixture.queue.snapshot().state == .completed)
        await fixture.finish()
    }

    // A missing report does not mean a missing timer.
    @Test func reportWaitsForCleanupAfterTheTimerAlreadyFailedTheItem() async throws {
        let fixture = try await TimerDiagnosticFixture(), recorder = fixture.recorder
        await fixture.source.holdEnd()
        try await fixture.queue.start()
        try await fixture.clock.advance(to: .seconds(10))
        try await downloadEventually { recorder.count(.endEntered) == 1 }
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        #expect(await fixture.state() == .failed)
        #expect(await fixture.queue.report(for: fixture.id) == nil)
        #expect(recorder.count(.endReturned) == 0)
        #expect(recorder.progress(deadline: .seconds(10)) == .cleanupEntered)
        #expect(fixture.observed.originalStage(deadline: .seconds(10)) == .cleanupEntered)
        await fixture.source.releaseEnd()
        try await fixture.waitForReport()
        try await downloadEventually { fixture.observed.originalStage(deadline: .seconds(10)) == .reportPublished }
        #expect(recorder.count(.endReturned) == 1)
        #expect(await fixture.queue.failureHistory(for: fixture.id) == [.stalled])
        await fixture.finish()
    }

    @Test func realClockFiresWithoutAnyManualAdvance() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource(), recorder = TimerDiagnosticRecorder(), limit = Duration.milliseconds(50)
        let queue = DownloadQueue(source: TimerDiagnosticSource(source, recorder: recorder), directory: try DownloadDirectory(root: root),
                                  clock: TimerDiagnosticClock(MonotonicDownloadClock(), recorder: recorder),
                                  timing: DownloadTiming(stalledAfter: limit))
        let id = try await queue.enqueue(downloadRequest())
        try await queue.start()
        recorder.record(.waitStarted)
        do {
            try await downloadEventually { await queue.report(for: id) != nil }
        } catch {
            let snapshot = recorder.snapshot(ending: .waitFailed)
            RealClockObservationWindow(snapshot, outcome: error is DownloadTestTimeout ? .watchdog : .otherError).publish()
            throw error
        }
        let observation = RealClockObservationWindow(recorder.snapshot(ending: .waitPassed), outcome: .passed)
        if timerDiagnosticSeconds > 0 { observation.publish() }
        #expect(await queue.failureHistory(for: id) == [.stalled])
        #expect(await source.attempts().count == 1)
        let entered = try #require(recorder.events.first { $0.stage == .sleepEntered })
        let deadline = try #require(entered.logical)
        #expect(deadline >= limit)
        #expect(recorder.progress(deadline: deadline) == .cleanupReturned)
        let checked = recorder.events.drop { !($0.stage == .sleepReturned && $0.logical == deadline) }.first { $0.stage == .clockRead }
        #expect(try #require(checked?.logical) >= deadline)
        await queue.shutdown()
    }
}
