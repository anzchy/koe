import Foundation
import Synchronization
import KoeDownload

// Stages one download attempt passes between arming its timer and publishing a
// report. Values are fixed names: no path, identifier or error text is recorded.
public enum TimerDiagnosticStage: String, Codable, CaseIterable, Sendable {
    case sleepEntered, sleepReturned, sleepCancelled, clockRead
    case endEntered, endReturned
    case watchdogExpired, reportObserved
    case waitStarted, waitPassed, waitFailed
}
public struct TimerDiagnosticEvent: Equatable, Sendable {
    public let stage: TimerDiagnosticStage
    /// Deadline for sleep stages, clock value for `clockRead`, otherwise nil.
    public let logical: Duration?
    /// Real time since the recorder was created.
    public let real: Duration
}
/// Atomic copy, including its actual final observation edge. No async reads.
public struct TimerDiagnosticSnapshot: Sendable {
    public let events: [TimerDiagnosticEvent]
    public let dropped: Int
}
/// The furthest boundary reached by the timer with one given deadline.
public enum TimerDiagnosticProgress: String, Codable, CaseIterable, Sendable {
    case notArmed, sleeping, cancelled, awakened, deadlineChecked, cleanupEntered, cleanupReturned, reportObserved
}

// Lock based on purpose: recording must not need the cooperative executor whose
// delays it measures. It holds a bounded number of events and counts the rest.
public final class TimerDiagnosticRecorder: Sendable {
    public static let capacity = 1024
    private struct State { var events: [TimerDiagnosticEvent] = []; var dropped = 0 }
    private let state = Mutex(State())
    private let start = ContinuousClock.now
    private let attribution: Bool
    public init() { attribution = false }
    // Internal test hook; ordinary public callers stay disabled.
    init(attribution: Bool) { self.attribution = attribution }
    /// The same time base as the events.
    public func now() -> Duration { start.duration(to: .now) }
    public func record(_ stage: TimerDiagnosticStage, logical: Duration? = nil) {
        let probe = attribution ? CIAttributionProbe.begin(stage == .sleepEntered ? .recorderSleep : .recorderOther, kind: .recorder) : nil
        let stamps: (UInt64?, UInt64?) = state.withLock {
            let acquired = probe == nil ? nil : CIAttributionProbe.rawTick()
            // Stamped inside the lock, so order and time always agree.
            let event = TimerDiagnosticEvent(stage: stage, logical: logical, real: start.duration(to: .now))
            let stamp = probe == nil ? nil : CIAttributionProbe.rawTick()
            if $0.events.count < Self.capacity { $0.events.append(event) } else { $0.dropped += 1 }
            return (acquired, stamp)
        }
        // Sink only after the original Mutex released; inside it only scalar
        // clock reads were added, never collector locking/encoding/allocation.
        if probe != nil {
            CIAttributionProbe.recorderReturned(probe, acquired: stamps.0, stamp: stamps.1, returned: CIAttributionProbe.rawTick())
        }
    }
    public func snapshot(ending boundary: TimerDiagnosticStage) -> TimerDiagnosticSnapshot {
        state.withLock {
            let edge = TimerDiagnosticEvent(stage: boundary, logical: nil, real: start.duration(to: .now))
            if $0.events.count < Self.capacity { $0.events.append(edge) } else { $0.dropped += 1 }
            return TimerDiagnosticSnapshot(events: $0.events, dropped: $0.dropped)
        }
    }
    public var events: [TimerDiagnosticEvent] { state.withLock { $0.events } }
    public var dropped: Int { state.withLock { $0.dropped } }
    public func count(_ stage: TimerDiagnosticStage, logical: Duration? = nil) -> Int {
        events.count { $0.stage == stage && (logical == nil || $0.logical == logical) }
    }

    /// Follows one deadline through the queue. With `until`, only events before
    /// the first event of that stage count, e.g. what had happened at the watchdog.
    public func progress(deadline: Duration, until limit: TimerDiagnosticStage? = nil) -> TimerDiagnosticProgress {
        var seen = events[...]
        if let limit, let end = seen.firstIndex(where: { $0.stage == limit }) { seen = seen[..<end] }
        guard seen.contains(where: { $0.stage == .sleepEntered && $0.logical == deadline }) else { return .notArmed }
        guard let awake = seen.firstIndex(where: { $0.stage == .sleepReturned && $0.logical == deadline }) else {
            return seen.contains { $0.stage == .sleepCancelled && $0.logical == deadline } ? .cancelled : .sleeping
        }
        let after = seen[awake...]
        if after.contains(where: { $0.stage == .reportObserved }) { return .reportObserved }
        if after.contains(where: { $0.stage == .endReturned }) { return .cleanupReturned }
        if after.contains(where: { $0.stage == .endEntered }) { return .cleanupEntered }
        if after.contains(where: { $0.stage == .clockRead && ($0.logical ?? .zero) >= deadline }) { return .deadlineChecked }
        return .awakened
    }
    public func firstTime(_ stage: TimerDiagnosticStage, logical: Duration? = nil) -> Duration? {
        events.first { $0.stage == stage && (logical == nil || $0.logical == logical) }?.real
    }
}

/// Holds arrivals until opened. Lets a control advance the clock between the
/// queue asking for a sleep and that sleep reaching the clock.
public actor TimerDiagnosticGate {
    private var isOpen: Bool
    private var waiting: [CheckedContinuation<Void, Never>] = []
    public init(open: Bool = false) { isOpen = open }
    public func pass() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
    public func arrivals() -> Int { waiting.count }
    public func open() {
        isOpen = true
        let released = waiting; waiting.removeAll()
        for continuation in released { continuation.resume() }
    }
}

/// Forwards every call to a real clock; only the observations are added.
public struct TimerDiagnosticClock: DownloadClock {
    private let base: any DownloadClock
    private let recorder: TimerDiagnosticRecorder
    private let gate: TimerDiagnosticGate?
    private let ignoresCancellation: Bool
    /// - Parameter ignoresCancellation: the base clock still decides when to
    ///   wake, but a cancelled timer returns normally, like a wake-up that was
    ///   already on its way when the queue cancelled it.
    public init(_ base: any DownloadClock, recorder: TimerDiagnosticRecorder,
                gate: TimerDiagnosticGate? = nil, ignoresCancellation: Bool = false) {
        self.base = base; self.recorder = recorder; self.gate = gate; self.ignoresCancellation = ignoresCancellation
    }
    public func elapsed() async -> Duration {
        let value = await base.elapsed()
        recorder.record(.clockRead, logical: value)
        return value
    }
    public func sleep(until deadline: Duration) async throws {
        recorder.record(.sleepEntered, logical: deadline)
        do {
            await gate?.pass()
            if ignoresCancellation { try await Task { try await base.sleep(until: deadline) }.value }
            else { try await base.sleep(until: deadline) }
        } catch { recorder.record(.sleepCancelled, logical: deadline); throw error }
        recorder.record(.sleepReturned, logical: deadline)
    }
}

/// Forwards every call to a real source; only the observations are added.
public struct TimerDiagnosticSource: DownloadSource {
    private let base: any DownloadSource
    private let recorder: TimerDiagnosticRecorder
    public init(_ base: any DownloadSource, recorder: TimerDiagnosticRecorder) { self.base = base; self.recorder = recorder }
    public func verify(_ request: DownloadRequest) async throws -> DownloadVerification { try await base.verify(request) }
    public func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        try await base.begin(request, attempt: attempt)
    }
    public func end(attempt: UUID) async {
        recorder.record(.endEntered)
        await base.end(attempt: attempt)
        recorder.record(.endReturned)
    }
}
