import Foundation
import Testing
import KoeSession
import KoeDownload
@testable import KoeProbeCore

@MainActor private final class DisplayTestClock {
    var value: Duration = .zero
    var waiting: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    var clock: ProbeDownloadDisplayClock {
        .init(now: { self.value }, sleepUntil: { try await self.sleep(until: $0) })
    }
    private func sleep(until deadline: Duration) async throws {
        if value >= deadline { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiting[id] = (deadline, continuation) }
            }
        } onCancel: { Task { @MainActor in self.waiting.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) } }
    }
    func advance(_ delta: Duration) {
        value += delta
        for id in waiting.filter({ $0.value.0 <= value }).map(\.key) { waiting.removeValue(forKey: id)?.1.resume() }
    }
}
private actor DisplayThrottleRuntime: ProbeNativeDownloadRunning {
    let item: UUID
    var ledger = DownloadBatchLedger()
    let savedTimingItem: UUID
    var savedTimingLedger = DownloadBatchLedger()
    let savedTimingEvidence: Bool
    var callback: (@Sendable (ProbeBatchEvent) async -> Void)?
    var run: CheckedContinuation<ProbeBatchSnapshot, any Error>?
    var queries = 0
    var holdNextReport = false
    var heldReport: CheckedContinuation<Void, Never>?
    var state = ProbeBatchState.running
    init(savedTimingEvidence: Bool = true) throws {
        let (list, entry) = probeDownloadFixture()
        item = try ledger.append(.init(session: list.session, entry: entry, candidate: .none))
        self.savedTimingEvidence = savedTimingEvidence
        savedTimingItem = try savedTimingLedger.append(.init(session: list.session, entry: entry, candidate: .none))
        try savedTimingLedger.update(savedTimingItem, state: .saved, received: entry.byteCount)
    }
    func ready() -> Bool { run != nil }
    func queryCount() -> Int { queries }
    func snapshot() -> ProbeBatchSnapshot {
        .init(state: state, progress: ledger.snapshot, currentItemID: item, reports: [], beganAt: .zero, endedAt: state == .running ? nil : .seconds(10))
    }
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        callback = update
        return try await withCheckedThrowingContinuation { run = $0 }
    }
    func progress(_ bytes: UInt64) async throws {
        try ledger.update(item, state: .receiving, received: bytes)
        await callback?(.progress(snapshot()))
    }
    func itemState(_ value: DownloadItemState) async { await callback?(.itemState(item, value)) }
    func audit(_ point: ProbeAuditPoint) async { await callback?(.auditing(item, point)) }
    func batchState(_ value: ProbeBatchState) async { state = value; await callback?(.state(value)) }
    func finish(_ final: ProbeBatchState) throws {
        state = final
        if final == .completed { try ledger.update(item, state: .saved, received: 73) }
        let pending = run; run = nil; pending?.resume(returning: snapshot())
    }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.auditUnavailable }
    func cancelNativeBatch() { state = .cancelled; let pending = run; run = nil; pending?.resume(throwing: CancellationError()) }
    func holdReport() { holdNextReport = true }
    func reportHeld() -> Bool { heldReport != nil }
    func releaseReport() { let pending = heldReport; heldReport = nil; pending?.resume() }
    func nativeTimingReport() async -> ProbeTimingReport {
        queries += 1
        let bytes = ledger.snapshot.receivedBytes
        let value: ProbeTimingReport
        if savedTimingEvidence && bytes > 0 {
            // Independent synthetic saved-report samples exercise numeric publication.
            // Active progress merely selects the sample's B/s; it is NOT save evidence.
            // Each sample has its own saved 73-byte item and coherent command/receive/
            // confirmation timeline. Vary duration, never relabel the active transfer.
            let last = Duration.seconds(1) + .seconds(73.0 / Double(bytes))
            let saved = last + .seconds(1)
            let timingSnapshot = ProbeBatchSnapshot(state: state, progress: savedTimingLedger.snapshot,
                currentItemID: nil, reports: [], beganAt: .zero, endedAt: state == .running ? nil : saved)
            value = ProbeTimingReport(intervals: [], transfers: [
                .init(itemID: savedTimingItem, requestedAt: .zero, firstEffectiveByteAt: .seconds(1),
                    lastEffectiveByteAt: last, savedAt: saved, endedAt: saved, effectiveBytes: 73,
                    requestBoundary: .commandSubmission)
            ], snapshot: timingSnapshot)
        } else {
            // Actual active, unsaved progress must never qualify as a saved summary.
            value = ProbeTimingReport(intervals: [], transfers: [
                .init(itemID: item, requestedAt: .zero, firstEffectiveByteAt: .seconds(1), lastEffectiveByteAt: .seconds(2), savedAt: nil, endedAt: .seconds(2), effectiveBytes: bytes, requestBoundary: .commandSubmission)
            ], snapshot: snapshot())
        }
        if holdNextReport {
            holdNextReport = false
            await withCheckedContinuation { heldReport = $0 }
        }
        return value
    }
}
private struct DisplayThrottleTimeout: Error {}
@MainActor private func displayEventually(_ predicate: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else { throw DisplayThrottleTimeout() }
        await Task.yield()
    }
}
@MainActor private func startDisplayTest(_ model: ProbeNativeDownloadModel, runtime: DisplayThrottleRuntime) async throws {
    model.present(probeDownloadFixture().0); model.selected = [0]
    model.outputDirectory = URL(fileURLWithPath: "/synthetic/output")
    model.targetsConfirmed = true; model.outputConfirmed = true; model.start()
    try await displayEventually { await runtime.ready() }
}
@Suite @MainActor struct ProbeDownloadDisplayThrottleTests {
    @Test func savedTimingSampleHasIndependentConsistentEvidence() async throws {
        let runtime = try DisplayThrottleRuntime()
        try await runtime.progress(10)
        let report = await runtime.nativeTimingReport()
        let active = await runtime.snapshot()
        let transfer = try #require(report.transfers.first)
        #expect(report.issues.isEmpty)
        #expect(report.transfers.count == 1)
        #expect(transfer.itemID != runtime.item)
        #expect(transfer.effectiveBytes == 73)
        #expect(transfer.savedConfirmationAt != nil)
        #expect(report.batch.rates.receivingBytesPerSecond == 10)
        #expect(report.batch.rates.requestToSavedBytesPerSecond != nil)
        #expect(active.progress.items.first?.state == .receiving)
        #expect(active.progress.receivedBytes == 10)
    }
    @Test func unsavedOnlyProgressRemainsUnmeasuredDespiteRawReceivingEvidence() async throws {
        let runtime = try DisplayThrottleRuntime(savedTimingEvidence: false), clock = DisplayTestClock()
        let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: clock.clock)
        try await startDisplayTest(model, runtime: runtime)
        try await runtime.progress(10); await model.waitForTiming()
        let report = await runtime.nativeTimingReport()
        #expect(model.progress?.receivedBytes == 10)
        #expect(report.transfers.count == 1)
        #expect(report.transfers.first?.savedConfirmationAt == nil)
        #expect(report.transfers.first?.rates.receivingBytesPerSecond == 10)
        #expect(report.batch.rates.receivingBytesPerSecond == nil)
        #expect(report.batch.rates.requestToSavedBytesPerSecond == nil)
        #expect(report.items.allSatisfy { $0.rates.receivingBytesPerSecond == nil && $0.rates.requestToSavedBytesPerSecond == nil })
        #expect(model.timingPresentation.sections[0].rateLines[0] == "接收期间：未测或不可计算")
        #expect(model.timingPresentation.sections[0].rateLines[1] == "请求至落盘：未测或不可计算")
        await model.cancel(); await model.waitForTiming()
    }
    @Test func progressAndTimingShareTheFiveHzGateAndTrailingValueWins() async throws {
        let runtime = try DisplayThrottleRuntime(), clock = DisplayTestClock()
        let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: clock.clock)
        try await startDisplayTest(model, runtime: runtime)
        try await runtime.progress(1); await model.waitForTiming()
        #expect(await runtime.queryCount() == 1)
        #expect(model.progress?.receivedBytes == 1)
        for bytes in 2...10 {
            clock.advance(.milliseconds(20))
            try await runtime.progress(UInt64(bytes)); await model.waitForTiming()
        }
        #expect(clock.value == .milliseconds(180))
        #expect(await runtime.queryCount() == 1)
        #expect(model.progress?.receivedBytes == 1)
        #expect(model.timingPresentation.sections[0].rateLines[0] == "接收期间：1.00 B/s")
        clock.advance(.milliseconds(20))
        try await displayEventually {
            let count = await runtime.queryCount()
            return model.progress?.receivedBytes == 10 && count >= 2
        }
        await model.waitForTiming()
        #expect(await runtime.queryCount() == 2)
        #expect(model.timingPresentation.sections[0].rateLines[0] == "接收期间：10.00 B/s")
        await model.cancel(); await model.waitForTiming()
    }
    @Test func auditStatusIsImmediateButDoesNotBypassTheNumericGate() async throws {
        let runtime = try DisplayThrottleRuntime(), clock = DisplayTestClock()
        let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: clock.clock)
        try await startDisplayTest(model, runtime: runtime)
        try await runtime.progress(1); await model.waitForTiming()
        await runtime.audit(.before); await model.waitForTiming()
        #expect(model.status.contains("下载前"))
        #expect(await runtime.queryCount() == 1)
        await runtime.audit(.after); await model.waitForTiming()
        #expect(model.status.contains("下载后"))
        #expect(await runtime.queryCount() == 1)
        await runtime.audit(.reconnected); await model.waitForTiming()
        #expect(model.status.contains("重连"))
        #expect(await runtime.queryCount() == 1)
        #expect(clock.value == .zero)
        await runtime.batchState(.paused(.downloadFailed)); await model.waitForTiming()
        #expect(model.batchState == .paused(.downloadFailed))
        #expect(model.timingPresentation.state.contains("已暂停"))
        #expect(await runtime.queryCount() == 2) // An actual failure flushes immediately.
        await model.cancel(); await model.waitForTiming()
    }
    @Test func delayedGetterCannotPublishTwoNumericReportsInsideOneWindow() async throws {
        let runtime = try DisplayThrottleRuntime(), clock = DisplayTestClock()
        let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: clock.clock)
        try await startDisplayTest(model, runtime: runtime)
        try await runtime.progress(1); await model.waitForTiming()
        clock.advance(.milliseconds(200))
        await runtime.holdReport(); try await runtime.progress(2)
        try await displayEventually { await runtime.reportHeld() }
        clock.advance(.milliseconds(180))
        await runtime.releaseReport(); await model.waitForTiming()
        #expect(model.timingPresentation.sections[0].rateLines[0] == "接收期间：2.00 B/s")
        clock.advance(.milliseconds(20))
        try await runtime.progress(3); await model.waitForTiming()
        #expect(await runtime.queryCount() == 3)
        #expect(model.progress?.receivedBytes == 3)
        #expect(model.timingPresentation.sections[0].rateLines[0] == "接收期间：2.00 B/s")
        clock.advance(.milliseconds(180))
        try await displayEventually { model.timingPresentation.sections[0].rateLines[0] == "接收期间：3.00 B/s" }
        await model.cancel(); await model.waitForTiming()
    }
    @Test func itemStatesArriveImmediatelyInsideTheNumericWindow() async throws {
        let runtime = try DisplayThrottleRuntime(), clock = DisplayTestClock()
        let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: clock.clock)
        try await startDisplayTest(model, runtime: runtime)
        try await runtime.progress(1); await model.waitForTiming()
        try await runtime.progress(10)
        for state in [DownloadItemState.connecting, .awaitingCompletion, .validating, .saved, .failed, .cancelled] {
            await runtime.itemState(state)
            #expect(model.itemStates[runtime.item] == state)
            #expect(clock.value == .zero)
            #expect(model.progress?.receivedBytes == 1)
            #expect(await runtime.queryCount() == 1)
        }
        await model.cancel(); await model.waitForTiming()
        #expect(!model.active && !model.busy && model.batchState == .cancelled)
        #expect(model.progress?.receivedBytes == 10)
    }
    @Test(arguments: [ProbeBatchState.completed, .paused(.downloadFailed)])
    func terminalAndFailureSnapshotsFlushImmediatelyWithoutAdvancingTheClock(final: ProbeBatchState) async throws {
        let runtime = try DisplayThrottleRuntime(), clock = DisplayTestClock()
        let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: clock.clock)
        try await startDisplayTest(model, runtime: runtime)
        try await runtime.progress(1); await model.waitForTiming()
        try await runtime.progress(10); await model.waitForTiming()
        await runtime.itemState(.validating)
        #expect(model.itemStates[runtime.item] == .validating)
        try await runtime.finish(final); await model.waitUntilSettled(); await model.waitForTiming()
        #expect(clock.value == .zero)
        #expect(model.batchState == final)
        #expect(model.progress?.receivedBytes == (final == .completed ? 73 : 10))
        #expect(model.timingPresentation.sections[0].rateLines[0] == (final == .completed ? "接收期间：73.00 B/s" : "接收期间：10.00 B/s"))
        let finalQueries = await runtime.queryCount()
        clock.advance(.seconds(1))
        // Final flush has no queued progress/timing timer left to overwrite it.
        #expect(clock.waiting.isEmpty)
        #expect(await runtime.queryCount() == finalQueries)
        await model.cancel(); await model.waitForTiming()
    }
}
