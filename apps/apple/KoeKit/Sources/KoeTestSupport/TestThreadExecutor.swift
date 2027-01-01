#if os(macOS)
import Foundation

// Some tests do long synchronous work (SQLite, hashing, fsync, large loops) inside
// tasks and actors. On the shared cooperative pool, which has one thread per core,
// that work delays every other test in the process. Here the same tests run on
// their own threads: all of them still start together, and no assertion or time
// limit changes.
// Unstructured tasks do not inherit this executor and stay on the shared pool.
public final class TestThreadExecutor: TaskExecutor, @unchecked Sendable {
    public static let shared = TestThreadExecutor(threads: max(2, ProcessInfo.processInfo.activeProcessorCount))
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    // Plain threads, not a dispatch or operation queue: those may be refused new
    // workers for as long as the cooperative pool is busy.
    private init(threads: Int) {
        for index in 0..<threads {
            let thread = Thread { [self] in work() }
            thread.name = "koe.tests.executor-\(index)"
            thread.start()
        }
    }
    public func enqueue(_ job: consuming ExecutorJob) {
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
#endif
