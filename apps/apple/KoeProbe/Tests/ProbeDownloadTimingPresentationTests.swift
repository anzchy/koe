import Foundation
import Testing
import KoeSession
import KoeDownload
import KoeProtocol
@testable import KoeProbeCore

private func timingDisplayFixture(state: ProbeBatchState = .completed) throws -> (ProbeTimingReport, ProbeBatchSnapshot) {
    let (list, _) = probeDownloadFixture()
    var ledger = DownloadBatchLedger()
    let item = try ledger.append(DownloadRequest(session: list.session, entry: list.entries[0], candidate: .none))
    try ledger.update(item, state: .saved, received: 73)
    let snapshot = ProbeBatchSnapshot(state: state, progress: ledger.snapshot, currentItemID: item, reports: [], beganAt: .zero, endedAt: .seconds(10))
    let intervals: [ProbeTimingInterval] = [
        .init(scope: .batch, phase: .batchEndToEnd, began: .zero, ended: .seconds(10)),
        .init(scope: .item(item), phase: .itemEndToEnd, began: .zero, ended: .seconds(9), succeeded: true),
        .init(scope: .item(item), phase: .connection, began: .zero, ended: .seconds(2), succeeded: false),
        .init(scope: .batch, phase: .authorizationWait, began: .zero, ended: .zero, observation: .notOccurred)
    ]
    let transfer = ProbeTransferTiming(itemID: item, requestedAt: .seconds(1), firstEffectiveByteAt: .seconds(2),
        lastEffectiveByteAt: .seconds(4), savedAt: .seconds(5), endedAt: .seconds(6), effectiveBytes: 73, requestBoundary: .commandSubmission)
    return (ProbeTimingReport(intervals: intervals, transfers: [transfer], snapshot: snapshot), snapshot)
}
private actor DisplayTimingRuntime: ProbeNativeDownloadRunning, ProbeModelRuntime {
    var report: ProbeTimingReport
    var result: ProbeBatchSnapshot
    var failControl = false
    var holdNextQuery = false
    var pendingQuery: CheckedContinuation<Void, Never>?
    init(report: ProbeTimingReport, result: ProbeBatchSnapshot) { self.report = report; self.result = result }
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot { result }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        if failControl { throw ProbeBatchIssue.auditUnavailable }
        return result
    }
    func cancelNativeBatch() {}
    func states() -> AsyncStream<ConnectionStatus> { AsyncStream { $0.finish() } }
    func currentSession() -> SessionContext { probeDownloadFixture().0.session }
    func verify(_ session: SessionContext) {}
    func discover() -> [AdvertisedCard] { [] }
    func connect(_ id: UUID, device: String, transport: String) {}
    func refresh() throws -> ListingReadResult { throw SessionFailure.unavailable }
    func disconnect() {}
    func set(_ report: ProbeTimingReport, result: ProbeBatchSnapshot) { self.report = report; self.result = result }
    func rejectControl() { failControl = true }
    func holdQuery() { holdNextQuery = true }
    func queryHeld() -> Bool { pendingQuery != nil }
    func releaseQuery() { let continuation = pendingQuery; pendingQuery = nil; continuation?.resume() }
    func nativeTimingReport() async -> ProbeTimingReport {
        let captured = report
        if holdNextQuery {
            holdNextQuery = false
            await withCheckedContinuation { pendingQuery = $0 } // deliberately noncooperative old read
        }
        return captured
    }
}
@Suite @MainActor struct ProbeDownloadTimingPresentationTests {
    @Test func measuredReportHasBatchAndOrdinalRatesWithExplicitUnitsAndBounds() throws {
        let (report, _) = try timingDisplayFixture()
        let view = ProbeTimingPresentation(report: report)
        #expect(view.sections.map(\.title) == ["整批", "条目 1"])
        #expect(view.sections.first?.rateLines == ["接收期间：36.50 B/s", "请求至落盘：18.25 B/s", "端到端：7.30 B/s"])
        #expect(view.sections.last?.rateLines == ["接收期间：36.50 B/s", "请求至落盘：18.25 B/s", "端到端：8.11 B/s"])
        #expect(report.batch.rates.endToEndBytesPerSecond == 7.3)
        #expect(report.items.first?.rates.endToEndBytesPerSecond == 73.0 / 9.0)
        #expect(report.stages.first(where: { $0.phase == .itemEndToEnd })?.interval?.ended == .seconds(9))
        #expect(report.stages.first(where: { $0.phase == .batchEndToEnd })?.interval?.ended == .seconds(10))
        #expect(view.sections.first?.countLine == "建连次数：1 次；建连失败次数：1 次")
        #expect(view.lines.contains { $0.contains("嵌套") && $0.contains("不能相加") })
        #expect(view.lines.contains { $0.contains("单调时钟") && $0.contains("有效字节") })
        #expect(view.lines.contains { $0.contains("notOccurred") })
        #expect(view.stageLines.contains { $0.contains("10.000 s") })
    }
    @Test(arguments: [0, 1, 2])
    func itemWallWithoutExplicitSuccessfulEvidenceRemainsUnmeasured(evidence: Int) throws {
        let (_, snapshot) = try timingDisplayFixture()
        let item = try #require(snapshot.currentItemID)
        let intervals: [ProbeTimingInterval] = evidence == 0 ? [] : [
            .init(scope: .item(item), phase: .itemEndToEnd, began: .zero, ended: .seconds(9), succeeded: evidence == 1 ? nil : false)
        ]
        let transfer = ProbeTransferTiming(itemID: item, requestedAt: .seconds(1), firstEffectiveByteAt: .seconds(2),
            lastEffectiveByteAt: .seconds(4), savedAt: .seconds(5), endedAt: .seconds(6), effectiveBytes: 73, requestBoundary: .commandSubmission)
        let report = ProbeTimingReport(intervals: intervals, transfers: [transfer], snapshot: snapshot)
        let view = ProbeTimingPresentation(report: report)
        #expect(view.sections.last?.rateLines == ["接收期间：36.50 B/s", "请求至落盘：18.25 B/s", "端到端：未测或不可计算"])
        #expect(report.items.first?.rates.endToEndBytesPerSecond == nil)
        #expect(report.batch.rates.endToEndBytesPerSecond == 7.3)
    }
    @Test func modelConsumesTheSharedReportAfterSettling() async throws {
        let (report, snapshot) = try timingDisplayFixture()
        let model = ProbeNativeDownloadModel(runtime: DisplayTimingRuntime(report: report, result: snapshot))
        model.present(probeDownloadFixture().0); model.selected = [0]
        model.outputDirectory = URL(fileURLWithPath: "/synthetic/output")
        model.targetsConfirmed = true; model.outputConfirmed = true
        model.start(); await model.waitUntilSettled(); await model.waitForTiming()
        #expect(model.timingPresentation == ProbeTimingPresentation(report: report))
        #expect(model.timingPresentation.sections.count == 2)
    }
}


@MainActor private func prepareTimingModel(_ model: ProbeNativeDownloadModel) {
    model.present(probeDownloadFixture().0); model.selected = [0]
    model.outputDirectory = URL(fileURLWithPath: "/synthetic/output")
    model.targetsConfirmed = true; model.outputConfirmed = true
}
private struct TimingDisplayTimeout: Error {}
@MainActor private func timingDisplayEventually(_ predicate: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else { throw TimingDisplayTimeout() }
        await Task.yield()
    }
}

@Suite @MainActor struct ProbeDownloadTimingMissingAndPrivacyTests {
    @Test func emptyDoesNotClaimZeroCostsAndExplicitNotOccurredIsDistinct() {
        let empty = ProbeTimingPresentation(report: .notMeasured)
        #expect(empty.sections.count == 1)
        #expect(empty.sections[0].rateLines.allSatisfy { $0.contains("未测或不可计算") })
        #expect(empty.sections[0].countLine == "建连次数：未测；建连失败次数：未测")
        #expect(empty.sections[0].phaseLines.allSatisfy { $0.contains("notMeasured") })
        let report = ProbeTimingReport(intervals: [
            .init(scope: .batch, phase: .connection, began: .zero, ended: .zero, observation: .notOccurred),
            .init(scope: .batch, phase: .authorizationWait, began: .zero, ended: .zero, observation: .notMeasured)
        ], transfers: [])
        let view = ProbeTimingPresentation(report: report)
        #expect(view.sections[0].countLine == "建连次数：0 次；建连失败次数：0 次")
        #expect(view.stageLines[0].contains("notOccurred") && !view.stageLines[0].contains("0.000 s"))
        #expect(view.stageLines[1].contains("notMeasured") && !view.stageLines[1].contains("0.000 s"))
    }
    @Test func invalidRatesAndZeroDenominatorsNeverRenderZeroOrInfinity() throws {
        for invalid in [Double?.none, .some(0), .some(-1), .some(.infinity), .some(.nan)] {
            #expect(ProbeTimingPresentation.rate(invalid) == "未测或不可计算")
        }
        #expect(ProbeTimingPresentation.rate(0.001) == "<0.01 B/s")
        #expect(ProbeTimingPresentation.duration(.nanoseconds(1)) == "<0.001 s")
        #expect(ProbeTimingPresentation.duration(nil) == "未测或不可计算")
        #expect(ProbeTimingPresentation.duration(.seconds(-1)) == "未测或不可计算")
        let transfer = ProbeTransferTiming(itemID: UUID(), requestedAt: .seconds(1), firstEffectiveByteAt: .seconds(1),
            lastEffectiveByteAt: .seconds(1), savedAt: .seconds(1), endedAt: .seconds(1), effectiveBytes: 73, requestBoundary: .commandSubmission)
        let report = ProbeTimingReport(intervals: [
            .init(scope: .batch, phase: .queued, began: .seconds(2), ended: .seconds(1))
        ], transfers: [transfer])
        let view = ProbeTimingPresentation(report: report)
        #expect(view.sections.allSatisfy { $0.rateLines.allSatisfy { $0.contains("未测或不可计算") } })
        #expect(view.sections.last?.title == "条目（序号未提供）")
        #expect(view.notes.contains { $0.contains("非法区间") })
        #expect(!view.lines.joined().contains("inf"))
    }
    @Test func nestedStagesRemainSeparateAndMappedAttemptsUseTheExplicitOrdinal() throws {
        let (fixture, snapshot) = try timingDisplayFixture()
        let attempt = UUID(), item = try #require(snapshot.currentItemID)
        let report = ProbeTimingReport(intervals: [
            .init(scope: .batch, phase: .reconnect, began: .zero, ended: .seconds(10)),
            .init(scope: .attempt(attempt), phase: .connection, began: .seconds(1), ended: .seconds(3), succeeded: true)
        ], transfers: [], snapshot: snapshot, attemptItems: [attempt: item])
        let view = ProbeTimingPresentation(report: report)
        #expect(view.stageLines.count == 2)
        #expect(view.stageLines[0].contains("10.000 s") && view.stageLines[0].contains("不能相加"))
        #expect(view.stageLines[1].contains("条目 1 · 传输尝试") && view.stageLines[1].contains("2.000 s"))
        #expect(!view.lines.joined().contains("12.000 s"))
        #expect(view.sections.last?.countLine == "建连次数：1 次；建连失败次数：0 次")
        #expect(!view.lines.joined().contains(attempt.uuidString))
        #expect(!ProbeTimingPresentation(report: fixture).lines.joined().contains(item.uuidString))
    }
    @Test func whitelistDoesNotExposeSnapshotMetadataCopyPathsOrInternalIdentifiers() throws {
        let serial = "SYNTHETIC-PRIVATE-SERIAL", filename = "synthetic-private-original"
        let path = "/synthetic/private-copy", digest = "synthetic-private-digest"
        let session = probeBatchSession(serial)
        let entry = RecordingEntry(index: "private-index", originalName: filename, recordedTime: "20260101000000", byteCount: 73)
        var ledger = DownloadBatchLedger()
        let item = try ledger.append(.init(session: session, entry: entry, candidate: .none))
        try ledger.update(item, state: .saved, received: 73)
        let copy = LocalCopy(location: URL(fileURLWithPath: path), byteCount: 73, contentDigest: digest)
        let report = ProbeBatchItemReport(id: item, ordinal: 1, report: .init(download: .saved(copy), retention: .init(status: .present)), observations: [], issue: nil)
        let snapshot = ProbeBatchSnapshot(state: .completed, progress: ledger.snapshot, currentItemID: item, reports: [report], beganAt: .zero, endedAt: .seconds(2))
        let timing = ProbeTimingReport(intervals: [], transfers: [], snapshot: snapshot)
        let text = ProbeTimingPresentation(report: timing).lines.joined(separator: "\n")
        for forbidden in [serial, filename, path, digest, entry.index, item.uuidString, session.generation.uuidString] {
            #expect(!text.contains(forbidden))
        }
        #expect(text.contains("条目 1"))
    }
}

@Suite @MainActor struct ProbeDownloadTimingLifecycleTests {
    @Test(arguments: [ProbeBatchState.running, .paused(.downloadFailed), .partial, .cancelled])
    func nonSuccessStatesKeepMeasuredDataWithoutClaimingCompletion(state: ProbeBatchState) async throws {
        let (report, snapshot) = try timingDisplayFixture(state: state)
        let model = ProbeNativeDownloadModel(runtime: DisplayTimingRuntime(report: report, result: snapshot))
        prepareTimingModel(model); model.start(); await model.waitUntilSettled(); await model.waitForTiming()
        #expect(model.timingPresentation == ProbeTimingPresentation(report: report))
        #expect(model.timingPresentation.state != "本批次已完成")
        #expect(model.timingPresentation.sections.first?.rateLines[0] == "接收期间：36.50 B/s")
        if case .paused = state { #expect(model.active && model.canControl) }
        await model.cancel(); await model.waitForTiming()
    }
    @Test func failedControlKeepsPausedQueueAndRefreshesMeasuredReport() async throws {
        let (report, snapshot) = try timingDisplayFixture(state: .paused(.downloadFailed))
        let runtime = DisplayTimingRuntime(report: report, result: snapshot), model = ProbeNativeDownloadModel(runtime: runtime)
        prepareTimingModel(model); model.start(); await model.waitUntilSettled(); await model.waitForTiming()
        await runtime.rejectControl(); await runtime.set(.notMeasured, result: snapshot)
        model.control(.retry); await model.waitUntilSettled(); await model.waitForTiming()
        #expect(model.active && !model.busy && model.canControl && model.batchState == .paused(.downloadFailed))
        #expect(model.timingPresentation == ProbeTimingPresentation(report: .notMeasured))
        await model.cancel(); await model.waitForTiming()
    }
    @Test func retryDiscardsAnOlderReadEvenWithinTheSameBatchGeneration() async throws {
        let (old, paused) = try timingDisplayFixture(state: .paused(.downloadFailed))
        let runtime = DisplayTimingRuntime(report: old, result: paused), model = ProbeNativeDownloadModel(runtime: runtime)
        await runtime.holdQuery(); prepareTimingModel(model); model.start(); await model.waitUntilSettled()
        try await timingDisplayEventually { await runtime.queryHeld() }
        var waiterStarted = false
        let oldRead = Task { @MainActor in waiterStarted = true; await model.waitForTiming() }
        try await timingDisplayEventually { waiterStarted }
        let (new, completed) = try timingDisplayFixture()
        await runtime.set(new, result: completed)
        model.control(.retry); await model.waitUntilSettled(); await model.waitForTiming()
        #expect(!model.active && !model.canControl && model.batchState == .completed)
        #expect(model.timingPresentation == ProbeTimingPresentation(report: new))
        await runtime.releaseQuery(); await oldRead.value
        #expect(model.timingPresentation == ProbeTimingPresentation(report: new))
    }
    @Test func appParentCancellationKeepsTheFinalTimingReport() async throws {
        let (old, paused) = try timingDisplayFixture(state: .paused(.downloadFailed))
        let runtime = DisplayTimingRuntime(report: old, result: paused), parent = ProbeModel(runtime: runtime)
        prepareTimingModel(parent.download); parent.download.start()
        await parent.download.waitUntilSettled(); await parent.download.waitForTiming()
        let (final, cancelled) = try timingDisplayFixture(state: .cancelled)
        await runtime.set(final, result: cancelled)
        await parent.cancel(); await parent.download.waitForTiming()
        #expect(!parent.download.active && !parent.download.busy && !parent.download.canControl)
        #expect(parent.download.timingPresentation == ProbeTimingPresentation(report: final))
    }
    @Test func hangingOldReportDoesNotBlockCancelOrOverwriteANewBatch() async throws {
        let (old, paused) = try timingDisplayFixture(state: .paused(.downloadFailed))
        let runtime = DisplayTimingRuntime(report: old, result: paused), model = ProbeNativeDownloadModel(runtime: runtime)
        await runtime.holdQuery(); prepareTimingModel(model); model.start(); await model.waitUntilSettled()
        try await timingDisplayEventually { await runtime.queryHeld() }
        var waiterStarted = false
        let oldRead = Task { @MainActor in waiterStarted = true; await model.waitForTiming() }
        try await timingDisplayEventually { waiterStarted }
        let (cancelledReport, cancelled) = try timingDisplayFixture(state: .cancelled)
        await runtime.set(cancelledReport, result: cancelled)
        var cancellationReturned = false
        let cancelling = Task { @MainActor in await model.cancel(); cancellationReturned = true }
        try await timingDisplayEventually { cancellationReturned }
        await cancelling.value; await model.waitForTiming()
        #expect(!model.active && !model.busy && model.batchState == .cancelled)
        #expect(model.timingPresentation == ProbeTimingPresentation(report: cancelledReport))
        let (_, completed) = try timingDisplayFixture()
        await runtime.set(.notMeasured, result: completed)
        prepareTimingModel(model); model.start(); await model.waitUntilSettled(); await model.waitForTiming()
        #expect(model.timingPresentation == ProbeTimingPresentation(report: .notMeasured))
        await runtime.releaseQuery(); await oldRead.value
        #expect(model.timingPresentation == ProbeTimingPresentation(report: .notMeasured))
    }
}
