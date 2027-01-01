import Foundation
import KoeProtocol

@_spi(CardAccess) public protocol CardDeadlineClock: Sendable { func wait(_ duration: Duration) async throws }
@_spi(CardAccess) public struct ContinuousCardDeadlineClock: CardDeadlineClock {
    public init() {}
    public func wait(_ duration: Duration) async throws { try await ContinuousClock().sleep(for: duration) }
}
private final class CardDeadlineLatch<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var waiting: CheckedContinuation<Value, any Error>?
    private var tasks: [Task<Void, Never>] = []
    func attach(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock(); let resolved = result
        if resolved == nil { waiting = continuation }
        lock.unlock(); if let resolved { continuation.resume(with: resolved) }
    }
    func track(_ task: Task<Void, Never>) {
        lock.lock(); let finished = result != nil
        if !finished { tasks.append(task) }; lock.unlock()
        if finished { task.cancel() }
    }
    @discardableResult func resolve(_ value: Result<Value, any Error>) -> Bool {
        lock.lock(); guard result == nil else { lock.unlock(); return false }
        result = value; let continuation = waiting; waiting = nil
        let running = tasks; tasks.removeAll(); lock.unlock()
        continuation?.resume(with: value); for task in running { task.cancel() }; return true
    }
}
@_spi(CardAccess) public func cardDeadline<T: Sendable>(_ duration: Duration, clock: any CardDeadlineClock = ContinuousCardDeadlineClock(),
    discard: @escaping @Sendable (T) async -> Void = { _ in },
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let latch = CardDeadlineLatch<T>()
    let value = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            latch.attach(continuation)
            let work = Task<Void, Never> {
                do {
                    try Task.checkCancellation()
                    let result = try await operation()
                    if !latch.resolve(.success(result)) { await discard(result) }
                } catch { latch.resolve(.failure(error)) }
            }
            latch.track(work)
            let timer = Task<Void, Never> {
                do { try await clock.wait(duration); try Task.checkCancellation(); latch.resolve(.failure(ProtocolFailure.timeout)) }
                catch { if !Task.isCancelled { latch.resolve(.failure(error)) } }
            }
            latch.track(timer)
        }
    } onCancel: { latch.resolve(.failure(CancellationError())) }
    // Cancellation can win just after work has transferred ownership to this
    // continuation but before its caller resumes. Dispose that value as well.
    if Task.isCancelled { await discard(value); throw CancellationError() }
    return value
}
