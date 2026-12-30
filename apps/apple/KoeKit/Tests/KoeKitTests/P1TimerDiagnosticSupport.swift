import Foundation
import KoeDownload
import KoeTestSupport

// The real queue, scripted source and manual clock, seen through recording
// forwarders. Nothing here models or replaces queue behaviour.
struct TimerDiagnosticFixture: Sendable {
    let root = downloadPrivateRoot()
    let source = DownloadScriptedSource()
    let clock = DownloadManualClock()
    let recorder = TimerDiagnosticRecorder()
    let queue: DownloadQueue
    let id: UUID

    init(gate: TimerDiagnosticGate? = nil, ignoresCancellation: Bool = false) async throws {
        queue = DownloadQueue(source: TimerDiagnosticSource(source, recorder: recorder),
                              directory: try DownloadDirectory(root: root),
                              clock: TimerDiagnosticClock(clock, recorder: recorder, gate: gate, ignoresCancellation: ignoresCancellation))
        id = try await queue.enqueue(downloadRequest())
    }
    func finish() async {
        await queue.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
    /// The timer's own sleep has reached the clock, so a later advance must wake it.
    func waitUntilSleeping(until deadline: Duration) async throws {
        try await downloadEventually { [clock] in await clock.sleepingDeadlines().contains(deadline) }
    }
    func waitUntilOnlyTimer(is deadline: Duration, notAt old: Duration) async throws {
        try await downloadEventually { [clock] in
            let sleeping = await clock.sleepingDeadlines()
            return sleeping.contains(deadline) && !sleeping.contains(old)
        }
    }
    func waitForReport() async throws {
        try await downloadEventually { [queue, id] in await queue.report(for: id) != nil }
        recorder.record(.reportObserved)
    }
    func state() async -> DownloadItemState? { await queue.snapshot().items.first { $0.id == id }?.state }
    func received() async -> UInt64? { await queue.snapshot().items.first { $0.id == id }?.received }
}

/// Bounded, content-free result of one run of the original failing sequence.
struct TimerDiagnosticRound: Codable, Sendable {
    let round: Int
    let timedOut: Bool
    /// Furthest stage when the unchanged five second watchdog gave up.
    let stageAtWatchdog: TimerDiagnosticProgress?
    /// Whether the report still arrived during one further five second wait.
    let reportedLater: Bool
    let failureCount: Int
    let onlyStalled: Bool
    let attempts: Int
    let milliseconds: [String: Int]
    let droppedEvents: Int
}
func timerDiagnosticMilliseconds(_ value: Duration) -> Int { Int(value / .milliseconds(1)) }

/// Same calls, same order and same watchdog as
/// `DownloadProgressTests.inactivityTimerRunsWithoutReceivingMoreEvents`.
func timerDiagnosticRound(_ round: Int) async throws -> TimerDiagnosticRound {
    let fixture = try await TimerDiagnosticFixture(), queue = fixture.queue, id = fixture.id, recorder = fixture.recorder
    try await queue.start()
    try await fixture.clock.advance(to: .seconds(10))
    var timedOut = false
    do { try await downloadEventually { await queue.report(for: id) != nil } }
    catch is DownloadTestTimeout { timedOut = true; recorder.record(.watchdogExpired) }
    // Diagnosis only: separates a late report from a lost one. It cannot turn
    // the timeout above into a pass.
    let reported = (try? await downloadEventually { await queue.report(for: id) != nil }) != nil
    if reported { recorder.record(.reportObserved) }
    let history = await queue.failureHistory(for: id)
    var times: [String: Int] = [:]
    for stage in TimerDiagnosticStage.allCases {
        let logical: Duration? = [.sleepEntered, .sleepReturned, .sleepCancelled].contains(stage) ? .seconds(10) : nil
        if let time = recorder.firstTime(stage, logical: logical) { times[stage.rawValue] = timerDiagnosticMilliseconds(time) }
    }
    let result = TimerDiagnosticRound(round: round, timedOut: timedOut,
        stageAtWatchdog: timedOut ? recorder.progress(deadline: .seconds(10), until: .watchdogExpired) : nil,
        reportedLater: timedOut && reported, failureCount: history.count, onlyStalled: history == [.stalled],
        attempts: await fixture.source.attempts().count, milliseconds: times, droppedEvents: recorder.dropped)
    await fixture.finish()
    return result
}
