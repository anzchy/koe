import Foundation

// These locks protect only continuation/task ownership, never connection state.
// The session actor owns all product state; a non-cooperative old callback cannot
// delay a deadline or resume a continuation twice.
final class SessionOperationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [UUID: @Sendable () -> Void] = [:]
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func add(_ callback: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        let invoke = cancelled
        if !invoke { handlers[id] = callback }
        lock.unlock()
        if invoke { callback() }
        return id
    }
    func remove(_ id: UUID) { lock.lock(); handlers.removeValue(forKey: id); lock.unlock() }
    func cancel() {
        lock.lock(); cancelled = true
        let callbacks = Array(handlers.values); handlers.removeAll(); lock.unlock()
        for callback in callbacks { callback() }
    }
}

private final class SessionDeadlineLatch<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var continuation: CheckedContinuation<Value, any Error>?
    private var tasks: [Task<Void, Never>] = []
    func attach(_ value: CheckedContinuation<Value, any Error>) {
        lock.lock()
        let resolved = result
        if resolved == nil { continuation = value }
        lock.unlock()
        if let resolved { value.resume(with: resolved) }
    }
    func track(_ task: Task<Void, Never>) {
        lock.lock(); let finished = result != nil
        if !finished { tasks.append(task) }
        lock.unlock()
        if finished { task.cancel() }
    }
    @discardableResult func resolve(_ value: Result<Value, any Error>) -> Bool {
        lock.lock()
        guard result == nil else { lock.unlock(); return false }
        result = value
        let waiting = continuation; continuation = nil
        let running = tasks; tasks.removeAll(); lock.unlock()
        waiting?.resume(with: value)
        for task in running { task.cancel() }
        return true
    }
}

enum SessionDeadline {
    static func run<Value: Sendable>(clock: any SessionTimeSource, timeout: Duration?,
        issue: ConnectionIssue, token: SessionOperationToken,
        discard: @escaping @Sendable (Value) async -> Void = { _ in },
        operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard !Task.isCancelled, !token.isCancelled else { throw ConnectionIssue.cancelled }
        let end: Duration?
        if let timeout { end = await clock.now() + timeout } else { end = nil }
        let latch = SessionDeadlineLatch<Value>()
        let registration = token.add { latch.resolve(.failure(ConnectionIssue.cancelled)) }
        defer { token.remove(registration) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                latch.attach(continuation)
                let work = Task<Void, Never> {
                    do {
                        try Task.checkCancellation()
                        guard !token.isCancelled else { throw ConnectionIssue.cancelled }
                        let value = try await operation()
                        if !latch.resolve(.success(value)) { await discard(value) }
                    } catch {
                        let publicIssue: ConnectionIssue
                        if error is CancellationError || token.isCancelled { publicIssue = .cancelled }
                        else { publicIssue = error as? ConnectionIssue ?? .interrupted }
                        latch.resolve(.failure(publicIssue))
                    }
                }
                latch.track(work)
                if let end {
                    let timer = Task<Void, Never> {
                        do {
                            try await clock.sleep(until: end)
                            try Task.checkCancellation()
                            latch.resolve(.failure(issue))
                        } catch {
                            if !Task.isCancelled { latch.resolve(.failure(ConnectionIssue.interrupted)) }
                        }
                    }
                    latch.track(timer)
                }
            }
        } onCancel: { token.cancel() }
    }
}
