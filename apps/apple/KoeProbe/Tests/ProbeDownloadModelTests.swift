import Foundation
import Testing
import KoeSession
import KoeDownload
@testable import KoeProbeCore

private actor NativeModelRuntime: ProbeNativeDownloadRunning {
    var calls = 0
    var granted: ProbeNativeDownloadAuthorization?
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                        update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        calls += 1; granted = authorization
        var ledger = DownloadBatchLedger()
        let request = DownloadRequest(session: authorization.snapshot.session, entry: authorization.targets[0], candidate: .none)
        let id = try ledger.append(request)
        await update(.itemState(id, .validating))
        try ledger.update(id, state: .saved, received: request.entry.byteCount)
        let snapshot = ProbeBatchSnapshot(state: .completed, progress: ledger.snapshot, currentItemID: nil, reports: [], beganAt: .zero, endedAt: .seconds(1))
        await update(.progress(snapshot)); await update(.state(.completed))
        return snapshot
    }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.busy }
    func cancelNativeBatch() {}
}
@Suite @MainActor struct ProbeDownloadModelTests {
    @Test func listingSelectionAndOutputChangesNeverAutomaticallyDownload() async throws {
        let runtime = NativeModelRuntime(), model = ProbeNativeDownloadModel(runtime: runtime)
        let (snapshot, _) = probeDownloadFixture()
        model.present(snapshot)
        model.selected = [0]; model.outputDirectory = URL(fileURLWithPath: "/synthetic/output")
        model.start()
        #expect(await runtime.calls == 0)
        model.targetsConfirmed = true; model.outputConfirmed = true
        #expect(await runtime.calls == 0)
        #expect(model.canStart)
        model.start(); await model.waitUntilSettled()
        #expect(await runtime.calls == 1)
        #expect(await runtime.granted?.targets.count == 1)
        #expect(model.active == false && model.busy == false)
        #expect(model.available == nil && !model.canStart)
        #expect(model.itemStates.values.contains(.saved))
    }
    @Test func changingTargetsOrDirectoryInvalidatesPriorConfirmation() async throws {
        let model = ProbeNativeDownloadModel(runtime: NativeModelRuntime())
        model.present(probeDownloadFixture().0)
        model.selected = [0]; model.targetsConfirmed = true
        model.outputDirectory = URL(fileURLWithPath: "/synthetic/output"); model.outputConfirmed = true
        #expect(model.canStart)
        model.selected = []
        #expect(!model.targetsConfirmed && !model.canStart)
        model.selected = [0]; model.targetsConfirmed = true
        model.outputDirectory = URL(fileURLWithPath: "/synthetic/other")
        #expect(!model.outputConfirmed && !model.canStart)
    }
    @Test func partialViewAndInvalidSelectionCannotAuthorizeNativeSource() async throws {
        let runtime = NativeModelRuntime(), model = ProbeNativeDownloadModel(runtime: runtime)
        let (snapshot, _) = probeDownloadFixture()
        model.present(ListSnapshot(session: snapshot.session, independentCount: 2, entries: snapshot.entries, coveredRanges: [1...1], completeness: .partial))
        model.selected = [0]; model.outputDirectory = URL(fileURLWithPath: "/synthetic/output")
        model.targetsConfirmed = true; model.outputConfirmed = true; model.start()
        #expect(await runtime.calls == 0)
        model.present(snapshot); model.selected = [99]; model.targetsConfirmed = true; model.outputConfirmed = true; model.start()
        #expect(await runtime.calls == 0)
    }
}
