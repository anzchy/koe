import Foundation
import KoeDownload
import KoeTransport

public actor DownloadManualClock: DownloadClock {
    private var value: Duration = .zero
    private var sleepers: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    // Issue 60: nil unless a test asks. Recording is synchronous inside this
    // actor, so it adds no suspension point and no executor hop.
    private let recorder: TimerDiagnosticRecorder?
    public init(recorder: TimerDiagnosticRecorder? = nil) { self.recorder = recorder }
    public func elapsed() -> Duration { recorder?.record(.clockRead, logical: value); return value }
    public func advance(to time: Duration) throws {
        guard time >= value else { throw DownloadIssue.invalidTransfer }
        value = time
        for id in Array(sleepers.keys) {
            if let (deadline, continuation) = sleepers[id], deadline <= time { sleepers.removeValue(forKey: id); continuation.resume() }
        }
    }
    public func sleep(until deadline: Duration) async throws {
        recorder?.record(.sleepEntered, logical: deadline)
        let id = UUID()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else if deadline <= value { continuation.resume() }
                    else { sleepers[id] = (deadline, continuation) }
                }
            } onCancel: { Task { await self.cancelSleeper(id) } }
        } catch { recorder?.record(.sleepCancelled, logical: deadline); throw error }
        recorder?.record(.sleepReturned, logical: deadline)
    }
    // Read-only view of registered, not yet resumed sleepers. It never resumes,
    // removes or reorders one, so existing callers keep their exact behaviour.
    public func sleepingDeadlines() -> [Duration] { sleepers.values.map { $0.0 }.sorted() }
    private func cancelSleeper(_ id: UUID) { sleepers.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
}

public actor DownloadScriptedSource: DownloadSource {
    private var check: DownloadVerification = .unchanged
    private var outcome: SendOutcome = .sent
    private var channels: [UUID: AsyncThrowingStream<DownloadInput, Error>.Continuation] = [:]
    private var starts: [UUID] = []
    private var requests: [DownloadRequest] = []
    private var ends: [UUID] = []
    private var holdClosing = false
    private var closing: [CheckedContinuation<Void, Never>] = []
    private var closeArrivals: [CheckedContinuation<Void, Never>] = []
    private let recorder: TimerDiagnosticRecorder?
    public init(recorder: TimerDiagnosticRecorder? = nil) { self.recorder = recorder }
    public func setVerification(_ value: DownloadVerification) { check = value }
    public func setOutcome(_ value: SendOutcome) { outcome = value }
    public func verify(_ request: DownloadRequest) -> DownloadVerification { check }
    public func begin(_ request: DownloadRequest, attempt: UUID) -> DownloadTransferStart {
        let pair = AsyncThrowingStream<DownloadInput, Error>.makeStream()
        channels[attempt] = pair.continuation; starts.append(attempt); requests.append(request)
        return DownloadTransferStart(outcome: outcome, input: pair.stream)
    }
    public func end(attempt: UUID) async {
        recorder?.record(.endEntered)
        channels.removeValue(forKey: attempt)?.finish()
        if holdClosing {
            await withCheckedContinuation { continuation in
                closing.append(continuation)
                for waiter in closeArrivals { waiter.resume() }
                closeArrivals.removeAll()
            }
        }
        ends.append(attempt)
        recorder?.record(.endReturned)
    }
    public func attempts() -> [UUID] { starts }
    public func begunRequests() -> [DownloadRequest] { requests }
    public func endedAttempts() -> [UUID] { ends }
    public func send(_ data: Data, on attempt: UUID) { channels[attempt]?.yield(.bytes(attempt: attempt, data)) }
    public func finish(on attempt: UUID) { channels[attempt]?.yield(.windowEnded(attempt: attempt)) }
    public func fail(on attempt: UUID) { channels[attempt]?.finish(throwing: DownloadIssue.invalidTransfer) }
    public func injectLate(_ data: Data, oldAttempt: UUID, into current: UUID) { channels[current]?.yield(.bytes(attempt: oldAttempt, data)) }
    public func holdEnd() { holdClosing = true }
    public func waitForEnd() async {
        if !closing.isEmpty { return }
        await withCheckedContinuation { closeArrivals.append($0) }
    }
    public func releaseEnd() {
        holdClosing = false
        let waiting = closing; closing.removeAll()
        for continuation in waiting { continuation.resume() }
    }
}
