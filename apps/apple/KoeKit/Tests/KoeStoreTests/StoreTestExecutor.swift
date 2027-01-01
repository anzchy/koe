#if os(macOS)
import Foundation
import Testing

// Store tests do synchronous SQLite, hashing and fsync work inside actors. On
// the shared cooperative pool, which has one thread per core, that work delays
// every other test in the process. Here the same tests run on their own threads:
// all of them still start together, and no assertion or time limit changes.
// Unstructured tasks do not inherit this executor and stay on the shared pool.
final class StoreTestExecutor: TaskExecutor, @unchecked Sendable {
    static let shared = StoreTestExecutor(threads: max(2, ProcessInfo.processInfo.activeProcessorCount))
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    // Plain threads, not a dispatch or operation queue: those may be refused new
    // workers for as long as the cooperative pool is busy.
    private init(threads: Int) {
        for index in 0..<threads {
            let thread = Thread { [self] in work() }
            thread.name = "koe.store-tests.executor-\(index)"
            thread.start()
        }
    }
    func enqueue(_ job: consuming ExecutorJob) {
        let next = UnownedJob(job)
        condition.lock()
        jobs.append(next)
        condition.signal()
        condition.unlock()
    }
    private func take() -> UnownedJob {
        condition.lock()
        defer { condition.unlock() }
        while jobs.isEmpty { condition.wait() }
        return jobs.removeFirst()
    }
    private func work() {
        while true {
            let job = take()
            autoreleasepool { job.runSynchronously(on: asUnownedTaskExecutor()) }
        }
    }
}

struct StoreExecutorTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await withTaskExecutorPreference(StoreTestExecutor.shared) { try await function() }
    }
}
extension Trait where Self == StoreExecutorTrait {
    /// Every suite in this target uses it; `test_ci_parent_wait_guard.py` checks that.
    static var storeExecutor: Self { Self() }
}
#endif
