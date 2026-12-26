import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeSession
import KoeDownload
import KoeTestSupport
@testable import KoeProbeCore

func probeBatchContract() throws -> ReceiveContract {
    var root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
    for _ in 0..<12 {
        let file = root.appendingPathComponent("contracts/p0/v1/receive.json")
        if FileManager.default.fileExists(atPath: file.path) { return try ReceiveContract.load(from: file) }
        root.deleteLastPathComponent()
    }
    throw ProbeBatchIssue.invalidSelection
}
func probeBatchSession(_ serial: String = "SYNTHETIC-BATCH") -> SessionContext {
    SessionContext(generation: UUID(), identity: .verifiedSerial(serial), firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
}
func probeBatchEntry(_ index: Int) -> RecordingEntry {
    RecordingEntry(index: String(index), originalName: "synthetic-\(index)", recordedTime: "20260101000000", byteCount: 73)
}
func probeBatchList(_ entries: [RecordingEntry], session: SessionContext = probeBatchSession(), complete: Bool = true) -> ListSnapshot {
    let ranges = stride(from: 1, through: entries.count, by: 5).map { $0...min($0 + 4, entries.count) }
    return ListSnapshot(session: session, independentCount: entries.count, entries: entries, coveredRanges: ranges, completeness: complete ? .complete : .partial)
}
actor ProbeBatchClock: DownloadClock {
    var submissionMoments: [ContinuousClock.Instant: Duration] = [:]
    func markSubmission(_ moment: ContinuousClock.Instant) { submissionMoments[moment] = value }
    func submissionTime(at moment: ContinuousClock.Instant) -> Duration? { submissionMoments[moment] }
    var value: Duration = .zero
    func elapsed() -> Duration { value }
    var waiting: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    func advance(_ duration: Duration) {
        value += duration
        for id in waiting.filter({ $0.value.0 <= value }).map(\.key) { waiting.removeValue(forKey: id)?.1.resume() }
    }
    func sleep(until deadline: Duration) async throws {
        if deadline <= value { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { waiting[id] = (deadline,c) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waiting.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
}
actor ProbeBatchSource: DownloadSource, ProbeTimingContext {
    var scopes: [ProbeTimingScope] = []
    func useTimingScope(_ scope: ProbeTimingScope) { scopes.append(scope) }
    func recordedScopes() -> [ProbeTimingScope] { scopes }
    var sent: [DownloadRequest] = []
    var ended = 0
    var fails = false
    var variant = "normal"
    var holdClosing = false
    var manual = false
    var manualInput: (UUID, AsyncThrowingStream<DownloadInput, any Error>.Continuation)?
    func driveManually() { manual = true }
    func readyForInput() -> Bool { manualInput != nil }
    func send(_ data: Data) { if let (id,c) = manualInput { c.yield(.bytes(attempt: id, data)) } }
    func finishInput() { if let (id,c) = manualInput { c.yield(.windowEnded(attempt: id)); c.finish() }; manualInput = nil }
    var endWaiter: CheckedContinuation<Void, Never>?
    func failTransfer() { fails = true }
    func recoverTransfer() { fails = false }
    func useVector(_ id: String) { variant = id }
    func holdEnd() { holdClosing = true }
    func endRegistered() -> Bool { endWaiter != nil }
    func releaseEnd() { holdClosing = false; let c = endWaiter; endWaiter = nil; c?.resume() }
    func sentRequests() -> [DownloadRequest] { sent }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        sent.append(request)
        if manual {
            let input = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
            manualInput = (attempt,input.continuation)
            return DownloadTransferStart(outcome: .sent, input: input.stream)
        }
        let contract = try probeBatchContract()
        let pieces = try contract.downloads.first { $0.id == variant }!.notifications.map { try SyntheticHex.decode($0) }
        let wire = pieces.reduce(into: Data()) { $0.append($1) }
        return DownloadTransferStart(outcome: .sent, input: AsyncThrowingStream { c in
            if fails { c.finish(throwing: DownloadIssue.invalidTransfer) }
            else { c.yield(.bytes(attempt: attempt, wire)); c.yield(.windowEnded(attempt: attempt)); c.finish() }
        })
    }
    func end(attempt: UUID) async { ended += 1; if holdClosing { await withCheckedContinuation { endWaiter = $0 } } }
    func sentCount() -> Int { sent.count }
}
enum ProbeAuditScript: Sendable { case value(ListSnapshot), failure }
actor ProbeBatchAuditor: ProbeCardAuditing {
    var reads: [ProbeAuditScript]
    var reconnections: [ProbeAuditScript]
    var readCount = 0
    var reconnectCount = 0
    var holdReconnection = false
    var reconnectWaiter: CheckedContinuation<Void, Never>?
    func holdReconnect() { holdReconnection = true }
    func reconnectRegistered() -> Bool { reconnectWaiter != nil }
    func releaseReconnect() { holdReconnection = false; let c = reconnectWaiter; reconnectWaiter = nil; c?.resume() }
    init(reads: [ProbeAuditScript], reconnections: [ProbeAuditScript]) { self.reads = reads; self.reconnections = reconnections }
    func snapshot() throws -> ListSnapshot {
        readCount += 1
        guard !reads.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reads.removeFirst() { case .value(let value): return value; case .failure: throw ProbeBatchIssue.auditUnavailable }
    }
    func reconnectAndSnapshot() async throws -> ListSnapshot {
        reconnectCount += 1
        if holdReconnection { await withCheckedContinuation { reconnectWaiter = $0 } }
        guard !reconnections.isEmpty else { throw ProbeBatchIssue.auditUnavailable }
        switch reconnections.removeFirst() { case .value(let value): return value; case .failure: throw ProbeBatchIssue.auditUnavailable }
    }
    func append(reads: [ProbeAuditScript], reconnects: [ProbeAuditScript]) { self.reads += reads; reconnections += reconnects }
}
func probeBatchRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("koe-probe-batch-\(UUID().uuidString)") }
func probeBatchRequests(_ baseline: ListSnapshot) -> [DownloadRequest] {
    baseline.entries.map { DownloadRequest(session: baseline.session, entry: $0, candidate: .none) }
}
func probeBatchEventually(_ condition: @escaping @Sendable () async -> Bool) async throws {
    for _ in 0..<50000 { if await condition() { return }; await Task.yield() }
    throw ProbeBatchIssue.auditUnavailable
}
@Suite struct ProbeBatchTests {
    @Test func selectedItemsFinishOnlyAfterThreeAuditsAndKeepValidatedCopies() async throws {
        let baseline = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)]), source = ProbeBatchSource()
        let auditor = ProbeBatchAuditor(reads: Array(repeating: .value(baseline), count: 4), reconnections: Array(repeating: .value(baseline), count: 2))
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await coordinator.start(requests: probeBatchRequests(baseline), baseline: baseline)
        await coordinator.waitUntilSettled()
        #expect(await coordinator.snapshot().state == .completed)
        let reports = await coordinator.reports()
        #expect(reports.count == 2)
        #expect(reports.allSatisfy { $0.outcome == .downloadSucceeded && $0.observations.count == 3 })
        #expect(await source.sentCount() == 2)
        #expect(await auditor.reconnectCount == 2)
        for report in reports {
            guard case .saved(let copy) = report.report.download else { Issue.record("Synthetic copy missing"); continue }
            #expect(try Data(contentsOf: copy.location).count == 73)
        }
    }
    @Test func q32AnomalyStopsNextItemAndPreservesBothObservationsAndCopy() async throws {
        let entries = [probeBatchEntry(1),probeBatchEntry(2)], baseline = probeBatchList(entries), source = ProbeBatchSource()
        let missing = probeBatchList([entries[1]])
        let auditor = ProbeBatchAuditor(reads: [.value(baseline),.value(baseline)], reconnections: [.value(missing)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await coordinator.start(requests: probeBatchRequests(baseline), baseline: baseline)
        await coordinator.waitUntilSettled()
        let report = try #require(await coordinator.reports().first)
        #expect(report.outcome == .savedRetentionAnomalous && report.requiresCardInspection)
        #expect(report.observations.count == 3)
        #expect(await source.sentCount() == 1)
        if case .saved(let copy) = report.report.download { #expect(FileManager.default.fileExists(atPath: copy.location.path)) }
        else { Issue.record("A retention failure lost the saved copy") }
    }
}

@Suite struct ProbeBatchSafetyTests {
    @Test(arguments: ["present", "unknown", "absent", "anomalous", "failed"])
    func fiveOutcomesKeepDownloadAndCardEvidenceSeparate(mode: String) async throws {
        let baseline = probeBatchList([probeBatchEntry(1)]), empty = probeBatchList([])
        let source = ProbeBatchSource()
        if mode == "failed" { await source.failTransfer() }
        let after: ProbeAuditScript = mode == "unknown" ? .failure : .value(mode == "absent" ? empty : baseline)
        let c: ProbeAuditScript = mode == "unknown" ? .failure : .value(["absent","anomalous"].contains(mode) ? empty : baseline)
        let auditor = ProbeBatchAuditor(reads: [.value(baseline),after], reconnections: [c])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline); await batch.waitUntilSettled()
        let result = try #require(await batch.reports().first)
        let expected: [String: ProbeBatchItemOutcome] = ["present":.downloadSucceeded,"unknown":.savedRetentionUnknown,"absent":.savedOriginalAbsent,"anomalous":.savedRetentionAnomalous,"failed":.downloadFailed]
        #expect(result.outcome == expected[mode])
        #expect(await source.sentCount() == 1)
        #expect((await batch.snapshot().state == .completed) == (mode == "present"))
        if mode != "failed" {
            guard case .saved(let copy) = result.report.download else { Issue.record("Retention altered the saved outcome"); return }
            #expect(try Data(contentsOf: copy.location).count == 73)
            #expect(result.observations.count == 3)
        }
    }
    @Test func nextSendWaitsForCoreEndAndExplicitReconnectAudit() async throws {
        let baseline = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)]), source = ProbeBatchSource()
        await source.holdEnd()
        let auditor = ProbeBatchAuditor(reads: Array(repeating: .value(baseline), count: 4), reconnections: Array(repeating: .value(baseline), count: 2))
        await auditor.holdReconnect()
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline)
        try await probeBatchEventually { await source.endRegistered() }
        #expect(await source.sentCount() == 1)
        #expect(await auditor.readCount == 1)
        await source.releaseEnd()
        try await probeBatchEventually { await auditor.reconnectRegistered() }
        #expect(await source.sentCount() == 1)
        #expect(await batch.reports().count == 1)
        await auditor.releaseReconnect(); await batch.waitUntilSettled()
        #expect(await source.sentCount() == 2)
        #expect(await batch.snapshot().state == .completed)
    }
    @Test func retentionRecheckReadsOnlyAndRequiresExplicitResume() async throws {
        let baseline = probeBatchList([probeBatchEntry(1)]), source = ProbeBatchSource()
        let auditor = ProbeBatchAuditor(reads: [.value(baseline),.failure], reconnections: [.failure])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline); await batch.waitUntilSettled()
        let old = try #require(await batch.reports().first)
        await #expect(throws: ProbeBatchIssue.savedCopyCannotBeRedownloaded) { try await batch.retryCurrentDownload() }
        await auditor.append(reads: [.value(baseline)], reconnects: [.value(baseline)])
        try await batch.recheckRetention(for: old.id)
        #expect(await source.sentCount() == 1)
        #expect(await batch.snapshot().state == .paused(.awaitingUserResume))
        let fresh = try #require(await batch.reports().first)
        #expect(fresh.report.download == old.report.download)
        #expect(fresh.report.retention.status == .present && fresh.observations.count == 5)
        try await batch.resumeAfterAudit(); await batch.waitUntilSettled()
        #expect(await source.sentCount() == 1)
        #expect(await batch.snapshot().state == .completed)
    }
    @Test(arguments: ["identity", "catalog", "partial", "coverage", "target"])
    func preflightCannotAuthorizeAgainstUncertainOrChangedFullCatalog(fault: String) async throws {
        let baseline = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)])
        let bad: ListSnapshot
        switch fault {
        case "identity": bad = probeBatchList(baseline.entries, session: probeBatchSession("SYNTHETIC-OTHER"))
        case "partial": bad = probeBatchList(baseline.entries, complete: false)
        case "coverage": bad = ListSnapshot(session: baseline.session, independentCount: 2, entries: baseline.entries, coveredRanges: [1...1], completeness: .complete)
        case "target": bad = probeBatchList([probeBatchEntry(99),probeBatchEntry(2)])
        default: bad = probeBatchList([probeBatchEntry(1),probeBatchEntry(99)])
        }
        let source = ProbeBatchSource(), auditor = ProbeBatchAuditor(reads: [.value(bad)], reconnections: [])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: [probeBatchRequests(baseline)[0]], baseline: baseline); await batch.waitUntilSettled()
        #expect(await source.sentCount() == 0)
        #expect(await batch.snapshot().state != .completed)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
    @Test func newSessionAndTemporaryIndexAreAcceptedOnlyWithSameFullMetadata() async throws {
        let baseline = probeBatchList([probeBatchEntry(1)])
        let freshSession = probeBatchSession()
        let observed = RecordingEntry(index: "91", originalName: "synthetic-1", recordedTime: "2026-01-01 00:00:00", byteCount: 73)
        let current = probeBatchList([observed], session: freshSession)
        let source = ProbeBatchSource(), auditor = ProbeBatchAuditor(reads: [.value(current),.value(current)], reconnections: [.value(current)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline); await batch.waitUntilSettled()
        let sent = try #require(await source.sentRequests().first)
        #expect(sent.session == freshSession && sent.entry.index == "91")
        #expect(await batch.snapshot().state == .completed)
    }
}

@Suite struct ProbeBatchRecoveryTests {
    @Test func anomalyRemainsInHistoryAndCannotResumeAnOldSelection() async throws {
        let baseline = probeBatchList([probeBatchEntry(1)]), missing = probeBatchList([]), source = ProbeBatchSource()
        let auditor = ProbeBatchAuditor(reads: [.value(baseline),.value(baseline)], reconnections: [.value(missing)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline); await batch.waitUntilSettled()
        let original = try #require(await batch.reports().first)
        await auditor.append(reads: [.value(baseline)], reconnects: [.value(baseline)])
        try await batch.recheckRetention(for: original.id)
        let report = try #require(await batch.reports().first)
        #expect(report.report.download == original.report.download)
        #expect(report.report.retention.status == .anomalous)
        #expect(report.observations.count == 5)
        await #expect(throws: ProbeBatchIssue.reselectRequired) { try await batch.resumeAfterAudit() }
        #expect(await source.sentCount() == 1)
    }
    @Test(arguments: [false, true])
    func downloadFailureRequiresExplicitRetryOrSkipWithNewAudit(skip: Bool) async throws {
        let baseline = probeBatchList([probeBatchEntry(1)]), source = ProbeBatchSource()
        await source.failTransfer()
        let auditor = ProbeBatchAuditor(reads: [.value(baseline)], reconnections: [])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline); await batch.waitUntilSettled()
        #expect(await source.sentCount() == 1)
        await source.recoverTransfer()
        await auditor.append(reads: [.value(baseline),.value(baseline)], reconnects: [.value(baseline)])
        if skip { try await batch.skipFailedAndContinue() } else { try await batch.retryCurrentDownload() }
        await batch.waitUntilSettled()
        let snapshot = await batch.snapshot()
        #expect(snapshot.state == (skip ? .partial : .completed))
        #expect(snapshot.progress.failureHistory == 1)
        #expect(snapshot.progress.unresolvedFailures == 0)
        #expect(snapshot.progress.receivedBytes == (skip ? 0 : 73))
        #expect(snapshot.progress.targetBytes == (skip ? 0 : 73))
        #expect(await source.sentCount() == (skip ? 1 : 2))
        if skip { #expect(snapshot.progress.fraction == nil) }
    }
    @Test func onlySelectedTargetsRunAndDuplicateBytesAreNotCountedTwice() async throws {
        let baseline = probeBatchList((1...8).map(probeBatchEntry)), source = ProbeBatchSource()
        await source.useVector("identical-overlap")
        let auditor = ProbeBatchAuditor(reads: Array(repeating: .value(baseline), count: 4), reconnections: Array(repeating: .value(baseline), count: 2))
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        let selected = probeBatchRequests(baseline)
        try await batch.start(requests: [selected[0],selected[7]], baseline: baseline); await batch.waitUntilSettled()
        let requests = await source.sentRequests(), snapshot = await batch.snapshot()
        #expect(requests.map(\.entry.originalName) == ["synthetic-1", "synthetic-8"])
        #expect(snapshot.state == .completed)
        #expect(snapshot.progress.receivedBytes == 146 && snapshot.progress.targetBytes == 146)
        #expect(snapshot.progress.fraction == 1)
        let scopes = await source.recordedScopes(), attempts = await batch.timings.attempts()
        #expect(scopes.contains(.item(snapshot.progress.items[0].id)))
        #expect(attempts.count == 2 && attempts.values.allSatisfy { snapshot.progress.items.map(\.id).contains($0) })
        #expect(snapshot.endToEndBytesPerSecond == nil) // manual clock did not advance
    }
    @Test func cancellingDuringRetentionKeepsSavedCopyAndCannotStartTheNextTarget() async throws {
        let baseline = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)]), source = ProbeBatchSource()
        let auditor = ProbeBatchAuditor(reads: [.value(baseline),.value(baseline)], reconnections: [.value(baseline)])
        await auditor.holdReconnect()
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline)
        try await probeBatchEventually { await auditor.reconnectRegistered() }
        let stopping = Task { await batch.cancel() }
        try await probeBatchEventually { await batch.snapshot().state == .cancelled }
        await auditor.releaseReconnect(); await stopping.value
        let result = try #require(await batch.reports().first)
        #expect(await batch.snapshot().state == .cancelled)
        #expect(await source.sentCount() == 1)
        if case .saved(let copy) = result.report.download { #expect(FileManager.default.fileExists(atPath: copy.location.path)) }
        else { Issue.record("Cancel during audit erased the complete copy") }
    }
}

@Suite struct ProbeBatchIdentityStopTests {
    @Test func wrongCardAfterSaveStopsBeforeAnyFurtherReconnectOrDownload() async throws {
        let baseline = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)])
        let other = probeBatchList(baseline.entries, session: probeBatchSession("SYNTHETIC-OTHER"))
        let source = ProbeBatchSource(), auditor = ProbeBatchAuditor(reads: [.value(baseline),.value(other)], reconnections: [.value(baseline)])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline); await batch.waitUntilSettled()
        let report = try #require(await batch.reports().first)
        #expect(report.outcome == .savedRetentionUnknown)
        let sends = await source.sentCount(), reconnects = await auditor.reconnectCount
        #expect(sends == 1 && reconnects == 0)
        await #expect(throws: ProbeBatchIssue.reselectRequired) { try await batch.recheckRetention(for: report.id) }
        await #expect(throws: ProbeBatchIssue.reselectRequired) { try await batch.resumeAfterAudit() }
        #expect(await source.sentCount() == 1)
    }
}

@Suite struct ProbeBatchSavedCancellationTests {
    @Test func cancelAtCoreCloseBarrierKeepsTheAlreadyValidatedCopy() async throws {
        let baseline = probeBatchList([probeBatchEntry(1),probeBatchEntry(2)]), source = ProbeBatchSource()
        await source.holdEnd()
        let auditor = ProbeBatchAuditor(reads: [.value(baseline)], reconnections: [])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline)
        try await probeBatchEventually { await source.endRegistered() }
        let cancellation = Task { await batch.cancel() }
        try await probeBatchEventually { await batch.snapshot().state == .cancelled }
        await source.releaseEnd(); await cancellation.value
        let report = try #require(await batch.reports().first)
        if case .saved(let copy) = report.report.download { #expect(FileManager.default.fileExists(atPath: copy.location.path)) }
        else { Issue.record("The core saved outcome was replaced during cancellation") }
        #expect(await source.sentCount() == 1)
        let snapshot = await batch.snapshot()
        #expect(snapshot.state == .cancelled && snapshot.progress.completedCount == 1 && snapshot.progress.cancelledCount == 1)
        #expect(snapshot.reports.count == 2)
    }
}
