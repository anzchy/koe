import Foundation
import Synchronization
import KoeDownload
import KoeTestSupport
#if os(macOS)
import Darwin
#endif

// The real queue, scripted source and manual clock, seen through recording
// forwarders. Nothing here models or replaces queue behaviour.
struct TimerDiagnosticFixture: Sendable {
    let root = downloadPrivateRoot()
    /// What the taps inside the source and clock see, as in the original method.
    let observed = TimerDiagnosticRecorder()
    let source: DownloadScriptedSource
    let clock: DownloadManualClock
    let recorder = TimerDiagnosticRecorder()
    let queue: DownloadQueue
    let id: UUID

    init(gate: TimerDiagnosticGate? = nil, ignoresCancellation: Bool = false) async throws {
        source = DownloadScriptedSource(recorder: observed); clock = DownloadManualClock(recorder: observed)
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

/// One machine-readable line on standard output. It starts on a new line so
/// unfinished output from another test cannot hide its fixed prefix.
func timerDiagnosticPrint(_ prefix: String, _ value: some Encodable) {
    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
    guard let data = try? encoder.encode(value) else { return }
    print("\n" + prefix + " " + String(decoding: data, as: UTF8.self))
}
var timerDiagnosticSeconds: Int {
    min(max(ProcessInfo.processInfo.environment["KOE_TIMER_DIAGNOSTIC_SECONDS"].flatMap { Int($0) } ?? 0, 0), 180)
}

/// Steps the existing retry/skip control had already completed.
enum TimerDiagnosticControlStep: String, Codable { case firstReportSeen, verifierHeld, operationThrew, operationFinished }
/// Fixed names only; an unlisted error is `otherError`, never its description.
enum TimerDiagnosticControlError: String, Codable {
    case none, invalidSize, invalidTransfer, invalidOgg, missingCompletion, stalled, completionTimeout
    case storageFailure, cancelled, staleAttempt, sendUnconfirmed, reselectRequired, stateUnknown, busy, invalidOrder, unexpectedReply
    case watchdog, cancellation, otherError
    init(_ error: (any Error)?) {
        switch error {
        case nil: self = .none
        case is DownloadTestTimeout: self = .watchdog
        case is CancellationError: self = .cancellation
        case let issue as DownloadIssue:
            switch issue {
            case .invalidSize: self = .invalidSize
            case .invalidTransfer: self = .invalidTransfer
            case .invalidOgg: self = .invalidOgg
            case .missingCompletion: self = .missingCompletion
            case .stalled: self = .stalled
            case .completionTimeout: self = .completionTimeout
            case .storageFailure: self = .storageFailure
            case .cancelled: self = .cancelled
            case .staleAttempt: self = .staleAttempt
            case .sendUnconfirmed: self = .sendUnconfirmed
            case .reselectRequired: self = .reselectRequired
            case .stateUnknown: self = .stateUnknown
            case .busy: self = .busy
            case .invalidOrder: self = .invalidOrder
            case .unexpectedReply: self = .unexpectedReply
            }
        default: self = .otherError
        }
    }
}
private struct TimerDiagnosticControlLine: Codable {
    let schema: Int, firstRetries: Bool, step: TimerDiagnosticControlStep, error: TimerDiagnosticControlError
}
/// Off unless diagnostics were requested. Synchronous, and reads only values the
/// caller already has, so it adds no suspension point to the test.
func timerDiagnosticControlTap(_ firstRetries: Bool, _ step: TimerDiagnosticControlStep, _ error: (any Error)? = nil) {
    guard timerDiagnosticSeconds > 0 else { return }
    timerDiagnosticPrint("KOE_TIMER_CONTROL", TimerDiagnosticControlLine(schema: 1, firstRetries: firstRetries, step: step, error: .init(error)))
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
        // A clock read of ten seconds is the queue's own deadline check, not
        // the earlier read made while the transfer was starting.
        let logical: Duration? = [.sleepEntered, .sleepReturned, .sleepCancelled, .clockRead].contains(stage) ? .seconds(10) : nil
        if let time = recorder.firstTime(stage, logical: logical) { times[stage.rawValue] = timerDiagnosticMilliseconds(time) }
    }
    let result = TimerDiagnosticRound(round: round, timedOut: timedOut,
        stageAtWatchdog: timedOut ? recorder.progress(deadline: .seconds(10), until: .watchdogExpired) : nil,
        reportedLater: timedOut && reported, failureCount: history.count, onlyStalled: history == [.stalled],
        attempts: await fixture.source.attempts().count, milliseconds: times, droppedEvents: recorder.dropped)
    await fixture.finish()
    return result
}

func timerDiagnosticChildProcesses() -> Int {
    #if os(macOS)
    var pids = [pid_t](repeating: 0, count: 256)
    return Int(max(0, proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))))
    #else
    return 0
    #endif
}

// The original method's own wait ---------------------------------------------
/// Furthest point the original method's timer had provably reached.
enum TimerOriginalStage: String, Codable, CaseIterable {
    case timerNotAtClock, sleeping, awakened, deadlineRead, failureRecorded, cleanupEntered, cleanupReturned, reportPublished
}
extension TimerDiagnosticRecorder {
    /// Valid only for the original sequence: one item, no bytes, nil policy and
    /// probe, clock advanced once after `start`. The queue then reads the clock
    /// at the deadline exactly three times: in `checkDeadline`, in `fail` after
    /// the failure is stored, and in `close` after the report is stored.
    func originalTimes(deadline: Duration) -> [TimerOriginalStage: Duration] {
        let seen = events
        var times: [TimerOriginalStage: Duration] = [:]
        times[.sleeping] = seen.first { $0.stage == .sleepEntered && $0.logical == deadline }?.real
        guard let woke = seen.firstIndex(where: { $0.stage == .sleepReturned && $0.logical == deadline }) else { return times }
        times[.awakened] = seen[woke].real
        let after = seen[woke...], reads = after.filter { $0.stage == .clockRead && ($0.logical ?? .zero) >= deadline }
        if reads.count > 0 { times[.deadlineRead] = reads[0].real }
        if reads.count > 1 { times[.failureRecorded] = reads[1].real }
        times[.cleanupEntered] = after.first { $0.stage == .endEntered }?.real
        times[.cleanupReturned] = after.first { $0.stage == .endReturned }?.real
        if reads.count > 2 { times[.reportPublished] = reads[2].real }
        return times
    }
    func originalStage(deadline: Duration, by limit: Duration? = nil) -> TimerOriginalStage {
        let times = originalTimes(deadline: deadline), end = limit ?? now()
        return TimerOriginalStage.allCases.last { stage in times[stage].map { $0 <= end } ?? false } ?? .timerNotAtClock
    }
}

/// Exists only when diagnostics are requested. A plain thread submits trivial
/// jobs at the test's own priority, so its samples cover this very wait.
final class TimerOriginalObserver: Sendable {
    static let interval = 0.1, capacity = 256
    private struct Canary { let submitted: Duration; var started: Duration? }
    private struct State { var canaries: [Canary] = [], children = 0, polls = 0, lastPoll = Duration.zero, stopped = false }
    let recorder = TimerDiagnosticRecorder()
    private let state = Mutex(State())
    private let priority = Task.currentPriority

    static func ifRequested() -> TimerOriginalObserver? {
        guard timerDiagnosticSeconds > 0 else { return nil }
        let observer = TimerOriginalObserver()
        Thread { observer.sample() }.start()
        return observer
    }
    private func sample() {
        for index in 0..<Self.capacity {
            let children = timerDiagnosticChildProcesses(), now = recorder.now()
            let stopped = state.withLock {
                if !$0.stopped { $0.canaries.append(Canary(submitted: now)); $0.children = max($0.children, children) }
                return $0.stopped
            }
            if stopped { return }
            Task.detached(priority: priority) { [self] in
                let started = recorder.now()
                state.withLock { $0.canaries[index].started = started }
            }
            Thread.sleep(forTimeInterval: Self.interval)
        }
    }
    func polled() { let now = recorder.now(); state.withLock { $0.polls += 1; $0.lastPoll = now } }
    func endWait() -> Duration { state.withLock { $0.stopped = true }; return recorder.now() }

    func publish(_ outcome: TimerOriginalFacts.Outcome, from begun: Duration, to ended: Duration, reportedLater: Bool? = nil) {
        let last = state.withLock { $0 }, deadline = Duration.seconds(10)
        var times = ["waitStarted": begun, "waitEnded": ended, "lastPoll": last.lastPoll]
        for (stage, time) in recorder.originalTimes(deadline: deadline) { times[stage.rawValue] = time }
        timerDiagnosticPrint("KOE_TIMER_ORIGINAL", TimerOriginalFacts(schema: 1, outcome: outcome,
            stage: recorder.originalStage(deadline: deadline, by: ended), reportedLater: reportedLater, priority: Int(priority.rawValue),
            polls: last.polls, droppedEvents: recorder.dropped, maxChildren: last.children,
            milliseconds: times.mapValues(timerDiagnosticMilliseconds),
            canaries: last.canaries.map { .init(submitted: timerDiagnosticMilliseconds($0.submitted), started: $0.started.map(timerDiagnosticMilliseconds)) }))
    }
}
/// Fixed names and integers only.
struct TimerOriginalFacts: Codable {
    enum Outcome: String, Codable { case passed, watchdog, otherError }
    struct Canary: Codable { let submitted: Int, started: Int? }
    let schema: Int, outcome: Outcome, stage: TimerOriginalStage, reportedLater: Bool?, priority: Int
    let polls: Int, droppedEvents: Int, maxChildren: Int
    let milliseconds: [String: Int], canaries: [Canary]
}
/// The existing helper itself when diagnostics are off. Otherwise the same
/// helper with the same limit; its error is always rethrown.
func timerOriginalWatch(_ observer: TimerOriginalObserver?) -> (@escaping @Sendable () async -> Bool) async throws -> Void {
    return { condition in
        guard let observer else { return try await downloadEventually(condition) }
        let begun = observer.recorder.now()
        do { try await downloadEventually { observer.polled(); return await condition() } }
        catch {
            let ended = observer.endWait()
            // The method has already failed. This only tells late from never seen.
            let later = (try? await downloadEventually(condition)) != nil
            observer.publish(error is DownloadTestTimeout ? .watchdog : .otherError, from: begun, to: ended, reportedLater: later)
            throw error
        }
        observer.publish(.passed, from: begun, to: observer.endWait())
    }
}
