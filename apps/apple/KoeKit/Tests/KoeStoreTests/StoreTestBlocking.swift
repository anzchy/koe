#if os(macOS)
import Foundation

// Test helpers wait for child processes with semaphores and blocking reads.
// On a cooperative pool thread such a wait stops unrelated tests as well, so
// the whole launch-and-wait runs here and only its Sendable result comes back.
// Assertions stay in the calling test.
enum StoreTestBlocking {
    // At most this many helpers run at once; more wait in the queue. A helper's
    // own time limit starts after its launch, so queueing never uses it up.
    static let limit = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "koe.store-tests.blocking"
        queue.maxConcurrentOperationCount = limit
        queue.qualityOfService = .default
        return queue
    }()

    /// Cancelling the caller does not abandon started work: like the direct
    /// calls it replaces, this returns only after the helper has finished.
    /// `work` must not call `run` itself, or it could wait for its own slot.
    static func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.addOperation { continuation.resume(with: Result { try work() }) }
        }
    }
}
#endif
