#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeDownload
@testable import KoeStore

private final class AllowanceSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: [String: Int64] = [:]
    func take(_ phase: String, _ state: URL) {
        var total: Int64 = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? [] {
            var value = stat(); if lstat(state.appendingPathComponent(name).path, &value) == 0 { total += Int64(value.st_blocks) * 512 }
        }
        lock.lock(); peak[phase] = max(peak[phase] ?? 0, total); lock.unlock()
    }
    func values() -> [String: Int64] { lock.lock(); defer { lock.unlock() }; return peak }
}
@Suite(.storeExecutor) struct StorageFaultAllowanceTests {
    // Allocated bytes of the state directory (database plus live rollback journal)
    // for the first managed download of a new library, which also creates the
    // business tables. Audio bytes are excluded: preflight adds them separately.
    @Test func measuredStateWritesOfAFirstDownloadStayWellInsideTheAllowance() async throws {
        let fixture = try await PR46Fixture.make(), state = fixture.reference.location.appendingPathComponent("state"), samples = AllowanceSamples()
        samples.take("before", state)
        _ = try await repairDownload(fixture, observer: { phase, _ in samples.take(phase.rawValue, state) })
        samples.take("after", state)
        let values = samples.values(), before = try #require(values["before"]), peak = try #require(values.values.max())
        let growth = UInt64(peak - before)
        // The sample must include the journal inside the registration transaction,
        // and the allowance must leave a wide margin over this small sample.
        #expect(growth > 0 && values["transactionBeforeCommit"] == peak)
        #expect(growth * 4 <= DownloadStorageAllowance.stateWriteBytes)
        await fixture.cleanup()
    }
}
#endif
