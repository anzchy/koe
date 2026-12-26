import Foundation
import KoeDownload

public enum ProbeNativeDownloadAction: Sendable { case retry, skip, recheck(UUID), resume }
public protocol ProbeNativeDownloadRunning: Sendable {
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                        update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
    func controlNativeBatch(_ action: ProbeNativeDownloadAction,
                            update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
    func cancelNativeBatch() async
    func nativeTimingIntervals() async -> [ProbeTimingInterval]
    func nativeTransferTimings() async -> [ProbeTransferTiming]
    func nativeTimingReport() async -> ProbeTimingReport
}
// Optional recovery controls. Existing runners reject them without changing the
// established action enum or revoking a whole batch's authorization.
public protocol ProbeNativeRecoveryControlling: Sendable {
    func cancelCurrentNativeDownload(update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
    func switchNativeDownload(to id: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
    func switchNativeDownload(to id: UUID, expectedCurrent: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
}
public extension ProbeNativeRecoveryControlling {
    func cancelCurrentNativeDownload(update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.busy }
    func switchNativeDownload(to id: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.invalidSelection }
    // A legacy runner cannot safely reinterpret a confirmation against its
    // latest current item. Real Model callers use this bound requirement only.
    func switchNativeDownload(to id: UUID, expectedCurrent: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.invalidSelection }
}
public extension ProbeNativeDownloadRunning {
    // Compatibility for old/synthetic runners. Empty means unmeasured, NOT
    // "discovery/authorization/connection did not occur" or zero overhead.
    func nativeTimingIntervals() async -> [ProbeTimingInterval] { [] }
    func nativeTransferTimings() async -> [ProbeTransferTiming] { [] }
    func nativeTimingReport() async -> ProbeTimingReport {
        let intervals = await nativeTimingIntervals(), transfers = await nativeTransferTimings()
        return ProbeTimingReport(intervals: intervals, transfers: transfers)
    }
}
// Definitions and audit/next-item ordering belong to ProbeBatchCoordinator's owner.
extension ProbeRuntime: ProbeCardAuditing, ProbeNativeDownloadRunning, ProbeTimingContext {}
extension ProbeRuntime: ProbeNativeRecoveryControlling {}
