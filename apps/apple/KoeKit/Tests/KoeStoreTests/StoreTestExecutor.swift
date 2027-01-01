#if os(macOS)
import Testing
import KoeTestSupport

struct StoreExecutorTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await withTaskExecutorPreference(TestThreadExecutor.shared) { try await function() }
    }
}
extension Trait where Self == StoreExecutorTrait {
    /// Every suite in this target uses it; `test_ci_parent_wait_guard.py` checks that.
    static var storeExecutor: Self { Self() }
}
#endif
