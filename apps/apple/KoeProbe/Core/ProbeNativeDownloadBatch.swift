import Foundation
import KoeDownload

public enum ProbeNativeDownloadAction: Sendable { case retry, skip, recheck(UUID), resume }
public protocol ProbeNativeDownloadRunning: Sendable {
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                        update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
    func controlNativeBatch(_ action: ProbeNativeDownloadAction,
                            update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot
    func cancelNativeBatch() async
}
// Definitions and audit/next-item ordering belong to ProbeBatchCoordinator's owner.
extension ProbeRuntime: ProbeCardAuditing, ProbeNativeDownloadRunning, ProbeTimingContext {}
