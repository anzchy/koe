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
