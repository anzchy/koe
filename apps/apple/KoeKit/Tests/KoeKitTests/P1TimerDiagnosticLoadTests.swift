import Foundation
import Synchronization
import Testing
import KoeTestSupport
#if os(macOS)
import Darwin
#endif

// Settings are read only by this suite. Without them it runs one ordinary round.
//   KOE_TIMER_DIAGNOSTIC_SECONDS  0...180  keep repeating rounds for this long
//   KOE_TIMER_DIAGNOSTIC_HOLD     0...width-1  STRESS ONLY: executor threads
//                                 blocked for the window, to narrow the pool
private struct TimerDiagnosticSettings: Codable {
    let seconds: Int, held: Int, width: Int
    static func current() -> Self {
        func value(_ name: String, _ range: ClosedRange<Int>) -> Int {
            let requested = ProcessInfo.processInfo.environment["KOE_TIMER_DIAGNOSTIC_" + name].flatMap { Int($0) } ?? 0
            return min(max(requested, range.lowerBound), range.upperBound)
        }
        let width = ProcessInfo.processInfo.activeProcessorCount
        return Self(seconds: value("SECONDS", 0...180), held: value("HOLD", 0...max(0, width - 1)), width: width)
    }
}

// How long a trivial job waits for a cooperative thread. A dedicated thread
// submits the jobs, so sampling continues while that pool is exhausted.
private final class TimerDiagnosticExecutorProbe: Sendable {
    struct Summary: Codable { var submitted = 0, started = 0, over1s = 0, over5s = 0, maxDelayMs = 0, maxChildren = 0 }
    private struct State { var summary = Summary(); var stopped = false }
    private let state = Mutex(State())
    func start() {
        let thread = Thread { [self] in
            while !(state.withLock { $0.stopped }) {
                let submitted = ContinuousClock.now, children = Self.childProcesses()
                state.withLock { $0.summary.submitted += 1; $0.summary.maxChildren = max($0.summary.maxChildren, children) }
                Task.detached { self.began(after: submitted.duration(to: .now)) }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        thread.start()
    }
    private func began(after delay: Duration) {
        state.withLock {
            $0.summary.started += 1
            $0.summary.maxDelayMs = max($0.summary.maxDelayMs, timerDiagnosticMilliseconds(delay))
            if delay >= .seconds(1) { $0.summary.over1s += 1 }
            if delay >= .seconds(5) { $0.summary.over5s += 1 }
        }
    }
    func stop() -> Summary { state.withLock { $0.stopped = true; return $0.summary } }
    private static func childProcesses() -> Int {
        #if os(macOS)
        var pids = [pid_t](repeating: 0, count: 256)
        return Int(max(0, proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))))
        #else
        return 0
        #endif
    }
}

private final class TimerDiagnosticHold: Sendable {
    private let entered = Mutex(0)
    private let release = DispatchSemaphore(value: 0)
    let count: Int
    init(_ count: Int) { self.count = count; for _ in 0..<count { Task.detached { self.block() } } }
    private func block() { entered.withLock { $0 += 1 }; release.wait() }
    var occupied: Int { entered.withLock { $0 } }
    func end() { for _ in 0..<count { release.signal() } }
}

private struct TimerDiagnosticReport: Codable {
    let schema: Int, settings: TimerDiagnosticSettings, occupied: Int, rounds: Int, timeouts: Int, slowestMs: Int
    let executor: TimerDiagnosticExecutorProbe.Summary
    let retained: [TimerDiagnosticRound]
}

@Suite struct P1TimerDiagnosticLoadTests {
    @Test func originalInactivitySequenceReportsWithinItsOwnWatchdog() async throws {
        let settings = TimerDiagnosticSettings.current()
        let probe = TimerDiagnosticExecutorProbe(), hold = TimerDiagnosticHold(settings.held)
        defer { hold.end() }
        probe.start()
        let end = ContinuousClock.now.advanced(by: .seconds(settings.seconds))
        var rounds = 0, timeouts = 0, slowest = 0, wrong = 0, retained: [TimerDiagnosticRound] = []
        repeat {
            rounds += 1
            let result = try await timerDiagnosticRound(rounds)
            if result.timedOut { timeouts += 1 }
            if !result.onlyStalled || result.attempts != 1 { wrong += 1 }
            let time = result.milliseconds[TimerDiagnosticStage.reportObserved.rawValue] ?? .max
            // Every timeout is kept, plus each new slowest round, up to a bound.
            if (result.timedOut || time > slowest), retained.count < 32 { retained.append(result) }
            slowest = max(slowest, time)
            if settings.seconds > 0 { try await ContinuousClock().sleep(for: .milliseconds(20)) }
        } while ContinuousClock.now < end
        let report = TimerDiagnosticReport(schema: 1, settings: settings, occupied: hold.occupied, rounds: rounds,
            timeouts: timeouts, slowestMs: slowest, executor: probe.stop(), retained: retained)
        if settings.seconds > 0 || timeouts > 0 {
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            print("KOE_TIMER_DIAGNOSTIC " + String(decoding: try encoder.encode(report), as: UTF8.self))
        }
        #expect(timeouts == 0, "original five second watchdog expired")
        #expect(wrong == 0)
    }
}
