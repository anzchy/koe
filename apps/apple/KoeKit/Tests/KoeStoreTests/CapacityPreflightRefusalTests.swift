#if os(macOS)
import Foundation
import Testing
@testable import KoeDownload
@testable import KoeStore

// The production comparison itself refuses. The seam only lowers the free space
// it sees: no stand-in policy throws, and no volume is filled.
@Suite(.storeExecutor) struct CapacityPreflightRefusalTests {
    private func required(_ fixture: PR46Fixture) -> UInt64 { UInt64(fixture.bytes.count) + DownloadStorageAllowance.stateWriteBytes }

    @Test func realCapacityRefusalSendsNothingAndKeepsTheOldCopyAndTitle() async throws {
        let fixture = try await PR46Fixture.make(count: 2), old = try await repairDownload(fixture, 1)
        guard case .saved(let oldCopy) = old.report.download, let oldAck = old.report.registration, oldAck.permitsContinuation,
              let oldID = oldAck.recordingID else { throw RepairSetupFailure() }
        try await repairSetTitle(fixture.library, RecordingID(oldID), "synthetic-kept-title")
        let files = try repairFiles(fixture.audio), rows = try await repairRows(fixture.library)
        let handoffs = try c4Count(fixture.reference, "SELECT count(*) FROM download_registration_handoffs")
        #expect(files == .init(partials: 0, formals: 1, inodes: 1) && rows == [1, 1, 1] && handoffs == 1)

        // One byte short of the audio plus the library's own allowance.
        let refused = try await attempt(fixture, available: required(fixture) - 1)
        #expect(refused.report.download == .failed(.storageFailure) && refused.report.attemptCopyFact == .noneFromThisAttempt)
        #expect(refused.stages == [.capacityPreflight])
        #expect(refused.transfers == 0)
        #expect(await fixture.traffic.snapshot().total["source.begin"] == 1) // only the old download
        #expect(try repairFiles(fixture.audio) == files)
        #expect(try await repairRows(fixture.library) == rows)
        #expect(try c4Count(fixture.reference, "SELECT count(*) FROM download_registration_handoffs") == handoffs)
        #expect(try Data(contentsOf: oldCopy.location) == fixture.bytes)
        let kept = try await fixture.library.recording(RecordingID(oldID))
        #expect(kept?.registration.title == "synthetic-kept-title" && kept?.registration.copy.id.rawValue == oldAck.copyID)

        // Exactly enough is accepted, so the comparison caused the refusal.
        let accepted = try await attempt(fixture, available: required(fixture))
        #expect(accepted.report.attemptCopyFact == .savedRegistered && accepted.stages.isEmpty && accepted.transfers == 1)
        await fixture.cleanup()
    }
    private func attempt(_ fixture: PR46Fixture, available: UInt64) async throws -> (report: DownloadReport, stages: [DownloadStorageStage], transfers: Int) {
        let recorder = DownloadStorageFaultRecorder(), source = fixture.source()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: fixture.policy(), recorder: recorder))
        let id = try await queue.enqueue(fixture.request(0)), events = await queue.events(for: id)
        try await ManagedCapacityTesting.$availableBytes.withValue(available) { try await queue.start() }
        let report = try await pr46Report(events), transfers = await source.attempts().count
        await queue.shutdown()
        return (report, recorder.records().map(\.stage), transfers)
    }

    // The refusal comes before any intent, so the Queue holds no operation.
    @Test func capacityRefusalCanBeRetriedWarmOnceSpaceReturns() async throws {
        let f = try await PR46Fixture.make(), kept = try await c4KeptCopy(f), batch = BatchID(), policy = c4Policy(f, batch)
        let old = try await ManagedCapacityTesting.$availableBytes.withValue(required(f) - 1) {
            try await c4RefusedBegin(f, batch: batch, kept: kept, base: policy, policy: policy)
        }
        #expect(old.report.download == .failed(.storageFailure))
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        #expect(await c2Issue { try await next.authorize(old) } == nil)
        guard case .saved = try await next.run().download else { throw PR46SetupFailure.incompleteControl }
        #expect(try await old.item().attempts.map(\.ordinal) == [1, 2])
        try await next.queue.retireLifecycle()
        #expect(await c4Occupancy(f.library) == nil)
        await old.cleanup()
    }
}
#endif
