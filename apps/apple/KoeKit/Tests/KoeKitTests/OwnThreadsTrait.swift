import Testing
import KoeTestSupport

// For tests with long synchronous work: real loopback transfers and exhaustive
// command loops. `test_ci_parent_wait_guard.py` names the ones that must use it.
struct OwnThreadsTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        #if os(macOS)
        try await withTaskExecutorPreference(TestThreadExecutor.shared) { try await function() }
        #else
        try await function()
        #endif
    }
}
extension Trait where Self == OwnThreadsTrait {
    static var ownThreads: Self { Self() }
}
