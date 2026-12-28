import Foundation
import Testing
import KoeSession
import KoeDownload
@testable import KoeProbeCore

private struct AuditIdentitySetup {
    let runtime: ProbeRuntime
    let radio: NativeRuntimeRadio
    let source: ProbeNativeDownloadSource
    let batch: ProbeBatchCoordinator
    let grant: ProbeNativeDownloadAuthorization
}
private func auditIdentitySetup(root: URL, fault: NativeRuntimeAuditFault, count: Int) async throws -> AuditIdentitySetup {
    let radio = NativeRuntimeRadio(recordCount: count), runtime = try ProbeRuntime(radio: radio)
    let card = try #require(try await runtime.discover().first)
    try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
    let snapshot = try await runtime.refresh().snapshot
    let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
    let source = try await runtime.makeNativeDownloadSource(grant)
    let batch = ProbeBatchCoordinator(source: source, auditor: runtime, directory: try DownloadDirectory(root: root), clock: MonotonicDownloadClock())
    await radio.ledger.setFault(fault)
    let requests = snapshot.entries.map { DownloadRequest(session: snapshot.session, entry: $0, candidate: .none) }
    try await batch.start(requests: requests, baseline: snapshot); await batch.waitUntilSettled()
    return AuditIdentitySetup(runtime: runtime, radio: radio, source: source, batch: batch, grant: grant)
}

@Suite struct ProbeAuditIdentityTests {
    @Test(arguments: [NativeRuntimeAuditFault.serial, .firmware, .manufacturer])
    func authenticatedMismatchAfterSaveCannotBeDowngradedOrRecoveredByOldSelection(fault: NativeRuntimeAuditFault) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-audit-identity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try await auditIdentitySetup(root: root, fault: fault, count: 2)
        let report = try #require(await setup.batch.reports().first)
        #expect(report.issue == .identityChanged)
        #expect(report.observations.map(\.point) == [.before, .after])
        #expect(report.observations.last?.issue == .identityChanged)
        #expect(await setup.batch.snapshot().state == .paused(.identityChanged))
        let counts = await setup.radio.ledger.auditCounts()
        #expect(counts.opened == 1)
        #expect(counts.reads == (fault == .serial ? 2 : 1)) // real SessionAuthenticator rejected the decrypted response
        #expect(await setup.radio.ledger.counts().1 == 1)
        await setup.radio.ledger.setFault(.none) // restoring the original card cannot revive the grant
        await #expect(throws: ProbeBatchIssue.identityChanged) { try await setup.runtime.snapshot() }
        await #expect(throws: ProbeBatchIssue.reselectRequired) { try await setup.batch.recheckRetention(for: report.id) }
        await #expect(throws: ProbeBatchIssue.reselectRequired) { try await setup.batch.resumeAfterAudit() }
        await setup.batch.waitUntilSettled()
        #expect(await setup.radio.ledger.auditCounts().opened == counts.opened)
        #expect(await setup.radio.ledger.counts().1 == 1)
        guard case .saved(let copy) = report.report.download else { Issue.record("Saved synthetic copy lost"); await setup.runtime.disconnect(); return }
        #expect(FileManager.default.fileExists(atPath: copy.location.path) && copy.byteCount == 73)
        await setup.runtime.disconnect()
    }

    @Test func temporaryUnavailableAuditCanStillBeRecheckedWithoutRedownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-audit-temporary-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try await auditIdentitySetup(root: root, fault: .temporary, count: 1)
        let before = try #require(await setup.batch.reports().first)
        #expect(before.issue == .auditUnavailable)
        #expect(before.report.retention.status == .unknown)
        try await setup.batch.recheckRetention(for: before.id)
        let after = try #require(await setup.batch.reports().first)
        #expect(after.report.download == before.report.download)
        #expect(after.issue == nil && after.report.retention.status == .present)
        #expect(await setup.radio.ledger.counts().1 == 1)
        try await setup.batch.resumeAfterAudit(); await setup.batch.waitUntilSettled()
        #expect(await setup.batch.snapshot().state == .completed)
        #expect(await setup.radio.ledger.counts().1 == 1)
        await setup.runtime.disconnect()
    }
}
