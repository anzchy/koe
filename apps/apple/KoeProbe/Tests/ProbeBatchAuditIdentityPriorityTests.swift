import Foundation
import Testing
import KoeDownload
import KoeProtocol
import KoeSession
@testable import KoeProbeCore

private enum PriorityAuditStep: Sendable { case value(ListSnapshot), issue(ProbeBatchIssue) }
private actor PriorityAuditor: ProbeCardAuditing {
    var reads: [PriorityAuditStep]
    var reconnects: [PriorityAuditStep]
    var readCount = 0, reconnectCount = 0
    init(reads: [PriorityAuditStep], reconnects: [PriorityAuditStep]) { self.reads = reads; self.reconnects = reconnects }
    func snapshot() throws -> ListSnapshot {
        readCount += 1
        guard !reads.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reads.removeFirst() { case .value(let value): return value; case .issue(let issue): throw issue }
    }
    func reconnectAndSnapshot() throws -> ListSnapshot {
        reconnectCount += 1
        guard !reconnects.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reconnects.removeFirst() { case .value(let value): return value; case .issue(let issue): throw issue }
    }
    func counts() -> [Int] { [readCount,reconnectCount] }
}
private func changedPriorityCatalog(_ list: ListSnapshot) -> ListSnapshot {
    let first = list.entries[0]
    let changed = RecordingEntry(index:first.index,originalName:first.originalName,recordedTime:first.recordedTime,byteCount:first.byteCount+1)
    return probeBatchList([changed]+list.entries.dropFirst(),session:list.session)
}
@Suite(.timeLimit(.minutes(1))) struct ProbeBatchAuditIdentityPriorityTests {
    @Test(arguments: ["temporary","catalog","temporary-error","catalog-error"])
    func reconnectIdentityOverridesEarlierIssueAndPermanentlyBlocksOldSelection(firstIssue: String) async throws {
        let list = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)])
        let wrong = probeBatchList(list.entries,session:probeBatchSession("SYNTHETIC-OTHER"))
        let after: PriorityAuditStep = firstIssue.hasPrefix("temporary") ? .issue(.auditUnavailable) : .value(changedPriorityCatalog(list))
        // This auditor has no identity latch. Its queued later observations are
        // the original identity, so only the coordinator can enforce invalidation.
        let reconnect: PriorityAuditStep = firstIssue.hasSuffix("-error") ? .issue(.identityChanged) : .value(wrong)
        let auditor = PriorityAuditor(reads:[.value(list),after,.value(list)],reconnects:[reconnect,.value(list)])
        let source = ProbeBatchSource(), clock = ProbeBatchClock()
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:clock)
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await batch.waitUntilSettled()
        let report = try #require(await batch.reports().first)
        #expect(report.issue == .identityChanged)
        #expect(await batch.snapshot().state == .paused(.identityChanged))
        #expect(await source.sentCount() == 1)
        let before = await auditor.counts()
        let pauseCount = await batch.timings.records().filter { $0.phase == .manualPause }.count
        await clock.advance(.seconds(5))
        await #expect(throws:ProbeBatchIssue.reselectRequired) { try await batch.recheckRetention(for:report.id) }
        await #expect(throws:ProbeBatchIssue.reselectRequired) { try await batch.resumeAfterAudit() }
        #expect(await auditor.counts() == before)
        #expect(await source.sentCount() == 1)
        #expect(await batch.timings.records().filter { $0.phase == .manualPause }.count == pauseCount)
        let final = try #require(await batch.reports().first)
        #expect(final.issue == .identityChanged && final.report.download == report.report.download)
        if case .saved(let copy) = final.report.download { #expect(FileManager.default.fileExists(atPath:copy.location.path)) }
        else { Issue.record("identity invalidation erased the saved synthetic copy") }
        await batch.cancel()
    }

    @Test(arguments:["temporary","catalog"])
    func nonIdentityIssuesStillPermitRetentionRecheck(kind: String) async throws {
        let list = probeBatchList([probeBatchEntry(1)])
        let after: PriorityAuditStep = kind == "temporary" ? .issue(.auditUnavailable) : .value(changedPriorityCatalog(list))
        let auditor = PriorityAuditor(reads:[.value(list),after,.value(list)],reconnects:[.value(list),.value(list)])
        let source = ProbeBatchSource()
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:ProbeBatchClock())
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await batch.waitUntilSettled()
        let original = try #require(await batch.reports().first)
        try await batch.recheckRetention(for:original.id)
        let checked = try #require(await batch.reports().first)
        #expect(checked.report.retention.status == .present && checked.issue == nil)
        #expect(checked.report.download == original.report.download)
        #expect(await auditor.counts() == [3,2])
        #expect(await source.sentCount() == 1)
        if kind == "temporary" {
            try await batch.resumeAfterAudit();await batch.waitUntilSettled()
            #expect(await batch.snapshot().state == .completed)
        } else {
            // Catalog recheck remains allowed, but does not revive an invalid
            // queue selection or authorize any new download.
            await #expect(throws:ProbeBatchIssue.reselectRequired) { try await batch.resumeAfterAudit() }
        }
        await batch.cancel()
    }

    @Test func beforeIdentityMismatchLatchesEvenWithoutASavedReport() async throws {
        let list = probeBatchList([probeBatchEntry(1)])
        let wrong = probeBatchList(list.entries,session:probeBatchSession("SYNTHETIC-OTHER"))
        let auditor = PriorityAuditor(reads:[.value(wrong),.value(list)],reconnects:[.value(list)])
        let source = ProbeBatchSource()
        let root = probeBatchRoot();defer { try? FileManager.default.removeItem(at:root) }
        let batch = ProbeBatchCoordinator(source:source,auditor:auditor,directory:try DownloadDirectory(root:root),clock:ProbeBatchClock())
        try await batch.start(requests:probeBatchRequests(list),baseline:list);await batch.waitUntilSettled()
        let id = try #require(await batch.snapshot().progress.items.first?.id)
        await #expect(throws:ProbeBatchIssue.reselectRequired) { try await batch.recheckRetention(for:id) }
        await #expect(throws:ProbeBatchIssue.reselectRequired) { try await batch.resumeAfterAudit() }
        #expect(await auditor.counts() == [1,0])
        #expect(await source.sentCount() == 0)
        await batch.cancel()
    }
}
