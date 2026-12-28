import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeSession
import KoeDownload
@testable import KoeProbeCore

enum RecoveryR2SwitchSignal: Equatable, Sendable { case closing, verifying, finished(Bool) }
enum RecoveryR2ValidationRace: Sendable { case cancelBatch, changedTarget, currentSaved, authorizationRevoked }

actor RecoveryR2VerifyingSource: DownloadSource {
    let source: any DownloadSource
    private var target: String?
    private var gate: RecoveryR2Gate?
    private var result: DownloadVerification = .unchanged
    init(_ source: any DownloadSource) { self.source = source }
    func holdVerification(of name: String, gate: RecoveryR2Gate) { target = name; self.gate = gate }
    func verificationChanges() { result = .changed }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification {
        if request.entry.originalName == target, let gate {
            self.gate = nil
            await gate.enter()
            if case .changed = result { return .changed }
        }
        return try await source.verify(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart { try await source.begin(request, attempt: attempt) }
    func end(attempt: UUID) async { await source.end(attempt: attempt) }
}
struct RecoveryR2BatchSetup: Sendable {
    let runtime: ProbeRuntime
    let batch: ProbeBatchCoordinator
    let source: RecoveryR2VerifyingSource
    let harness: RecoveryR2Harness
    let clock: RecoveryR2Clock
    let list: ListSnapshot
}
func recoveryR2Batch(_ root: URL, count: Int = 3) async throws -> RecoveryR2BatchSetup {
    let harness = RecoveryR2Harness(), clock = RecoveryR2Clock()
    let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: count), clock: clock)
    let list = try await recoveryR2Read(runtime)
    let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: list.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
    let source = RecoveryR2VerifyingSource(try await runtime.makeNativeDownloadSource(grant))
    let batch = ProbeBatchCoordinator(source: source, auditor: runtime, directory: try DownloadDirectory(root: root), clock: clock)
    try await batch.start(requests: list.entries.map { DownloadRequest(session: list.session, entry: $0, candidate: .none) }, baseline: list)
    return RecoveryR2BatchSetup(runtime: runtime, batch: batch, source: source, harness: harness, clock: clock, list: list)
}
func recoveryR2Switch(_ batch: ProbeBatchCoordinator, target: UUID,
                      signals: AsyncStream<RecoveryR2SwitchSignal>.Continuation) -> Task<Bool, Never> {
    Task {
        do {
            let accepted = try await batch.switchImmediately(to: target, confirmed: true)
            signals.yield(.finished(accepted)); return accepted
        } catch { signals.yield(.finished(false)); return false }
    }
}

@Suite @MainActor struct ProbeTargetSwitchTests {
    @Test func confirmedModelSwitchReachesActualRuntimeAndDoesNotReissueOldCurrent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-model-r3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: 4), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let target = try #require(model.progress?.items[3].id)
        #expect(model.requestImmediateSwitch(to: target))
        let switching = Task { await model.confirmImmediateSwitch() }
        let chosen = await harness.transfer(3)
        #expect(chosen.request.originalName == "sample-4")
        try await old.lateGarbage(); try await chosen.complete(bytes)
        let remaining = await harness.transfer(4)
        #expect(remaining.request.originalName == "sample-3")
        try await remaining.complete(bytes)
        #expect(await switching.value)
        await model.waitUntilSettled()
        #expect(model.batchState == .partial && model.progress?.completedCount == 3 && model.progress?.cancelledCount == 1)
        #expect(await harness.count() == 4)
        await model.cancel()
    }

    @Test func staleConfirmationNeverCancelsANaturallyAdvancedCurrentItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-stale-r3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: 4), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        #expect(model.requestImmediateSwitch(to: try #require(model.progress?.items[3].id)))
        try await old.complete(bytes)
        let current = await harness.transfer(3)
        await recoveryR2Wait { model.currentItemID == model.progress?.items[2].id }
        #expect(await model.confirmImmediateSwitch() == false)
        #expect(await current.isClosed() == false)
        try await current.complete(bytes); try await harness.transfer(4).complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .completed && model.progress?.cancelledCount == 0)
        #expect(await harness.count() == 4)
        await model.cancel()
    }

    @Test func savedCopyWinningTheCloseBarrierRemainsSavedAndOnlyRetentionOrResumeIsAllowed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-saved-r3-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try await recoveryR2Batch(root), bytes = try recoveryR2Payload()
        try await setup.harness.transfer(1).complete(bytes)
        let current = await setup.harness.transfer(2), gate = RecoveryR2Gate()
        await current.holdClose(gate); try await current.complete(bytes)
        await gate.waitForEntry()
        await recoveryR2Wait(setup.batch) { $0.progress.items[1].state == .validating }
        #expect(try recoveryR2FormalFiles(root).count == 2)
        let stopping = Task { try await setup.batch.cancelCurrentDownload() }
        await setup.batch.waitForRecoveryInterruptionForTesting()
        await gate.release(); try await stopping.value
        let result = await setup.batch.snapshot()
        #expect(result.state == .paused(.awaitingUserResume) && result.progress.completedCount == 2)
        #expect(result.reports[1].outcome == .downloadSucceeded)
        await #expect(throws: ProbeBatchIssue.savedCopyCannotBeRedownloaded) { try await setup.batch.retryCurrentDownload() }
        await #expect(throws: ProbeBatchIssue.savedCopyCannotBeRedownloaded) { try await setup.batch.skipFailedAndContinue() }
        #expect(await setup.harness.count() == 2)
        try await setup.batch.resumeAfterAudit()
        try await setup.harness.transfer(3).complete(bytes)
        await setup.batch.waitUntilSettled()
        #expect(await setup.batch.snapshot().state == .completed)
        await setup.runtime.disconnect()
    }

    @Test func cancellingConfirmationLeavesCurrentDownloadRunningAndRejectsUnknownOrSavedTargets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-confirm-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let current = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await current.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let progress = try #require(model.progress), saved = progress.items[0].id, target = progress.items[2].id
        #expect(!model.requestImmediateSwitch(to: UUID()))
        #expect(!model.requestImmediateSwitch(to: saved))
        let requested = model.requestImmediateSwitch(to: target)
        #expect(requested)
        guard requested else { await model.cancel(); return }
        #expect(model.pendingSwitchTarget == target)
        #expect(ProbeNativeDownloadModel.immediateSwitchWarning.contains("取消") && ProbeNativeDownloadModel.immediateSwitchWarning.contains("从头"))
        model.cancelImmediateSwitchConfirmation()
        #expect(model.pendingSwitchTarget == nil)
        #expect(await current.isClosed() == false)
        #expect(await harness.count() == 2 && model.progress?.items[1].received == 16)
        try await current.complete(bytes)
        try await harness.transfer(3).complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .completed && model.progress?.completedCount == 3)
        #expect(await harness.count() == 3)
        await model.cancel()
    }

    @Test func confirmedSwitchDrainsOldEpochUpdatesLedgerAndNeverAutomaticallyRedownloadsCancelledItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-drain-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let baseline = try await recoveryR2Baseline(root.appendingPathComponent("baseline"), count: 4)
        let baselineBytes = try Data(contentsOf: baseline.location), bytes = try recoveryR2Payload()
        let setup = try await recoveryR2Batch(root.appendingPathComponent("batch"), count: 4)
        try await setup.harness.transfer(1).complete(bytes)
        let old = await setup.harness.transfer(2)
        await setup.clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait(setup.batch) { $0.progress.items[1].received == 16 }
        let before = await setup.batch.snapshot(), oldID = before.progress.items[1].id, target = before.progress.items[3].id
        let saved = try recoveryR2Saved(before.reports.first), savedBytes = try Data(contentsOf: saved.location)
        let readsBefore = await setup.harness.windowCount()
        let signals = AsyncStream<RecoveryR2SwitchSignal>.makeStream()
        let closing = RecoveryR2Gate(onEntry: { signals.continuation.yield(.closing) })
        await old.holdClose(closing)
        let switching = recoveryR2Switch(setup.batch, target: target, signals: signals.continuation)
        var iterator = signals.stream.makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first == .closing)
        guard first == .closing else {
            await closing.release(); _ = await switching.value
            await setup.batch.cancel(); await setup.runtime.disconnect(); return
        }
        #expect(await old.isClosed() == false)
        #expect(await setup.harness.count() == 2)
        #expect(await setup.harness.windowCount() == readsBefore)
        #expect(try Data(contentsOf: saved.location) == savedBytes)
        await closing.release()
        #expect(await switching.value)
        let targetTransfer = await setup.harness.transfer(3)
        #expect(targetTransfer.request.originalName == "sample-4")
        #expect(targetTransfer.generation != old.generation && targetTransfer.request.attempt != old.request.attempt)
        #expect(await setup.harness.windowCount() >= readsBefore + 3)
        let switched = await setup.batch.snapshot()
        #expect(switched.currentItemID == target && switched.progress.items.first { $0.id == oldID }?.state == .cancelled)
        #expect(switched.progress.cancelledCount == 1 && switched.progress.targetBytes == 219)
        try await old.lateGarbage()
        try await targetTransfer.complete(bytes)
        let remaining = await setup.harness.transfer(4)
        #expect(remaining.request.originalName == "sample-3")
        try await remaining.complete(bytes)
        await setup.batch.waitUntilSettled()
        let result = await setup.batch.snapshot()
        #expect(result.state == .partial && result.progress.completedCount == 3 && result.progress.cancelledCount == 1)
        #expect(await setup.harness.count() == 4) // old sample-2 never reissued
        #expect(await setup.batch.history(for: oldID).contains { if case .cancelled = $0.report.download { return true }; return false })
        #expect(try Data(contentsOf: saved.location) == savedBytes && Data(contentsOf: baseline.location) == baselineBytes)
        await setup.runtime.disconnect()
    }

    @Test(arguments: [RecoveryR2ValidationRace.cancelBatch, .changedTarget, .currentSaved, .authorizationRevoked])
    func validationAwaitRechecksCancellationTargetChangesAndSavedProtection(race: RecoveryR2ValidationRace) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-validation-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try await recoveryR2Batch(root), bytes = try recoveryR2Payload()
        try await setup.harness.transfer(1).complete(bytes)
        let current = await setup.harness.transfer(2)
        await setup.clock.advance(.seconds(1)); try await current.partial(bytes)
        await recoveryR2Wait(setup.batch) { $0.progress.items[1].received == 16 }
        let target = await setup.batch.snapshot().progress.items[2].id
        let signals = AsyncStream<RecoveryR2SwitchSignal>.makeStream()
        let validating = RecoveryR2Gate(onEntry: { signals.continuation.yield(.verifying) })
        await setup.source.holdVerification(of: "sample-3", gate: validating)
        let switching = recoveryR2Switch(setup.batch, target: target, signals: signals.continuation)
        var iterator = signals.stream.makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first == .verifying)
        guard first == .verifying else {
            await validating.release(); _ = await switching.value
            await setup.batch.cancel(); await setup.runtime.disconnect(); return
        }
        #expect(await current.isClosed() == false)
        #expect(await setup.harness.count() == 2)
        switch race {
        case .cancelBatch:
            let updates = await setup.batch.updates()
            let cancelling = Task { await setup.batch.cancel() }
            for await event in updates { if case .state(.cancelled) = event { break } }
            await validating.release()
            #expect(await switching.value == false)
            await cancelling.value
            #expect(await setup.harness.count() == 2)
        case .changedTarget:
            await setup.source.verificationChanges(); await validating.release()
            #expect(await switching.value == false)
            #expect(await current.isClosed() == false)
            #expect(await setup.harness.count() == 2)
            await setup.batch.cancel()
        case .currentSaved:
            try await current.complete(bytes)
            await recoveryR2Wait(setup.batch) { $0.progress.items[1].state == .saved }
            await validating.release()
            _ = await switching.value // refusal or a protected saved race is safe
            let last = await setup.harness.transfer(3); try await last.complete(bytes)
            await setup.batch.waitUntilSettled()
            #expect(await setup.harness.count() == 3)
            #expect(await setup.batch.snapshot().progress.completedCount == 3)
            #expect(await setup.batch.reports().filter { if case .saved = $0.report.download { return true }; return false }.count == 3)
        case .authorizationRevoked:
            await setup.runtime.disconnect(); await validating.release()
            #expect(await switching.value == false)
            #expect(await setup.harness.count() == 2)
            await setup.batch.cancel()
        }
        await setup.runtime.disconnect()
    }

    @Test func unconfirmedAndInvalidRequestsNeverCloseCurrentOrSendAnotherDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-switch-deny-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try await recoveryR2Batch(root), bytes = try recoveryR2Payload()
        try await setup.harness.transfer(1).complete(bytes)
        let current = await setup.harness.transfer(2)
        await setup.clock.advance(.seconds(1)); try await current.partial(bytes)
        await recoveryR2Wait(setup.batch) { $0.progress.items[1].received == 16 }
        let snapshot = await setup.batch.snapshot()
        #expect(try await setup.batch.switchImmediately(to: snapshot.progress.items[2].id, confirmed: false) == false)
        await #expect(throws: ProbeBatchIssue.self) { try await setup.batch.switchImmediately(to: UUID(), confirmed: true) }
        await #expect(throws: ProbeBatchIssue.self) { try await setup.batch.switchImmediately(to: snapshot.progress.items[0].id, confirmed: true) }
        #expect(await current.isClosed() == false)
        #expect(await setup.harness.count() == 2)
        await setup.batch.cancel(); await setup.runtime.disconnect()
    }
}

// The observer adapter forwards real Runtime controls unchanged. It only holds
// selected event delivery to expose the cross-actor stale-confirmation window.
private actor RecoveryR1DelayedObserver: ProbeNativeDownloadRunning, ProbeNativeRecoveryControlling {
    let runtime: ProbeRuntime
    private var previousCurrent: UUID?
    private var gate: RecoveryR2Gate?
    private var progressOnly = false
    init(_ runtime: ProbeRuntime) { self.runtime = runtime }
    func delayNewCurrent(after id: UUID, gate: RecoveryR2Gate, progressOnly: Bool = false) {
        previousCurrent = id; self.gate = gate; self.progressOnly = progressOnly
    }
    private func deliver(_ event: ProbeBatchEvent, to update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async {
        if let previousCurrent, let gate {
            let hold: Bool
            switch event {
            case .auditing(let id, _): hold = !progressOnly && id != previousCurrent
            case .progress(let snapshot):
                let changedCurrent = snapshot.currentItemID != nil && snapshot.currentItemID != previousCurrent
                let previousState = snapshot.progress.items.first { $0.id == previousCurrent }?.state
                hold = changedCurrent || (!progressOnly && previousState != .receiving)
            case .itemState(let id, let state): hold = !progressOnly && id == previousCurrent && state != .receiving
            case .report(let report): hold = !progressOnly && report.id == previousCurrent
            default: hold = false
            }
            if hold { await gate.enter() }
        }
        await update(event)
    }
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        try await runtime.runNativeBatch(authorization) { await self.deliver($0, to: update) }
    }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        try await runtime.controlNativeBatch(action) { await self.deliver($0, to: update) }
    }
    func cancelCurrentNativeDownload(update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        try await runtime.cancelCurrentNativeDownload(update: update)
    }
    func switchNativeDownload(to id: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        try await runtime.switchNativeDownload(to: id, confirmed: confirmed, update: update)
    }
    func switchNativeDownload(to id: UUID, expectedCurrent: UUID, confirmed: Bool, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        try await runtime.switchNativeDownload(to: id, expectedCurrent: expectedCurrent, confirmed: confirmed, update: update)
    }
    func cancelNativeBatch() async { await runtime.cancelNativeBatch() }
    func nativeTimingReport() async -> ProbeTimingReport { await runtime.nativeTimingReport() }
}
private enum RecoveryR1ConfirmationOutcome: Equatable, Sendable { case finished(Bool), currentCloseBegan }

// The injected failure is delivered through the existing DownloadSource seam.
// The real Kit queue owns/latches its history and executes the held close.
private actor RecoveryR1HistoryFailureSource: DownloadSource {
    let base: any DownloadSource
    let issue: DownloadIssue
    let close: RecoveryR2Gate
    private var rejected: Set<UUID> = []
    init(base: any DownloadSource, issue: DownloadIssue, close: RecoveryR2Gate) {
        self.base = base; self.issue = issue; self.close = close
    }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification { try await base.verify(request) }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        if request.entry.originalName == "sample-2" { rejected.insert(attempt); throw issue }
        return try await base.begin(request, attempt: attempt)
    }
    func end(attempt: UUID) async {
        if rejected.contains(attempt) { await close.enter() }
        await base.end(attempt: attempt)
    }
}

extension ProbeTargetSwitchTests {
    @Test func confirmedSwitchReleasesControlBeforeTargetCompletesAndAllowsAnotherCurrentStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-r1-live-control-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: 4), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let target = try #require(model.progress?.items[3].id), waiting = try #require(model.progress?.items[2].id)
        let saved = try recoveryR2Saved(model.reports.first), savedBytes = try Data(contentsOf: saved.location)
        #expect(model.requestImmediateSwitch(to: target))
        let completion = RecoveryR1Signal<Bool>()
        let switching = Task { let accepted = await model.confirmImmediateSwitch(); await completion.publish(accepted); return accepted }
        let chosen = await harness.transfer(3)
        #expect(chosen.request.originalName == "sample-4")
        await clock.advance(.seconds(1)); try await chosen.partial(bytes)
        await recoveryR2Wait { model.progress?.items.first(where: { $0.id == target })?.received == 16 }
        // No target completion is supplied. A successful control must not own
        // recoveryBusy/nativeRecoveryOperation for the rest of this transfer.
        let returned = try? await recoveryR1Within { try await completion.wait() }
        #expect(returned == true)
        #expect(model.canStopCurrentDownload)
        #expect(model.canRequestImmediateSwitch(to: waiting))
        guard returned == true, model.canStopCurrentDownload else {
            await model.cancel(); _ = await switching.value; return
        }
        #expect(await model.cancelCurrentDownload())
        await model.waitUntilSettled()
        #expect(model.canControl && model.active && model.currentItemID == target)
        #expect(await harness.count() == 3)
        #expect(try recoveryR2FormalFiles(root).count == 1)
        model.control(.retry) // old grant must remain usable, only by explicit retry
        let retried = await harness.transfer(4)
        #expect(retried.request.originalName == "sample-4")
        try await old.lateGarbage(); try await chosen.lateGarbage(); try await retried.complete(bytes)
        let remaining = await harness.transfer(5)
        #expect(remaining.request.originalName == "sample-3")
        try await remaining.complete(bytes); await model.waitUntilSettled()
        #expect(model.batchState == .partial && model.progress?.completedCount == 3)
        #expect(await harness.count() == 5)
        #expect(try Data(contentsOf: saved.location) == savedBytes)
        await model.cancel(); _ = await switching.value
    }

    @Test func staleConfirmationIsRejectedWhenActualCurrentAdvancedButObserverIsHeld() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-r1-stale-actor-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: 4), clock: clock)
        let runner = RecoveryR1DelayedObserver(runtime), list = try await recoveryR2Read(runtime)
        let displayClock = RecoveryR2DisplayClock()
        let model = ProbeNativeDownloadModel(runtime: runner, displayClock: .init(now: { displayClock.now() }, sleepUntil: { _ in throw CancellationError() }))
        model.present(list); model.selected = Set(list.entries.indices); model.outputDirectory = root
        model.targetsConfirmed = true; model.outputConfirmed = true
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let oldID = try #require(model.currentItemID), target = try #require(model.progress?.items[3].id)
        #expect(model.requestImmediateSwitch(to: target))
        let observer = RecoveryR2Gate(); await runner.delayNewCurrent(after: oldID, gate: observer)
        try await old.complete(bytes)
        let actual = await harness.transfer(3)
        await observer.waitForEntry()
        #expect(actual.request.originalName == "sample-3")
        #expect(model.currentItemID == oldID && model.pendingSwitchTarget == target)
        #expect(model.progress?.items[1].state == .receiving)
        let outcome = RecoveryR1Signal<RecoveryR1ConfirmationOutcome>()
        let close = RecoveryR2Gate(onEntry: { await outcome.publish(.currentCloseBegan) })
        await actual.holdClose(close)
        let confirmation = Task {
            let accepted = await model.confirmImmediateSwitch()
            await outcome.publish(.finished(accepted)); return accepted
        }
        // GREEN rejects before close; RED reaches the real current-3 close gate.
        // Either path signals, and even a broken path has a bounded observation.
        let first = try? await recoveryR1Within { try await outcome.wait() }
        #expect(first == .finished(false))
        #expect(await harness.count() == 3)
        await close.release(); await observer.release()
        await model.cancel(); _ = await confirmation.value
        #expect(try recoveryR2FormalFiles(root).count == 2)
    }

    @Test func auditingNewCurrentInvalidatesPendingConfirmationBeforeProgressDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-r1-auditing-prompt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: 4), clock: clock)
        let runner = RecoveryR1DelayedObserver(runtime), list = try await recoveryR2Read(runtime)
        let displayClock = RecoveryR2DisplayClock()
        let model = ProbeNativeDownloadModel(runtime: runner, displayClock: .init(now: { displayClock.now() }, sleepUntil: { _ in throw CancellationError() }))
        model.present(list); model.selected = Set(list.entries.indices); model.outputDirectory = root
        model.targetsConfirmed = true; model.outputConfirmed = true
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let oldID = try #require(model.currentItemID), current = try #require(model.progress?.items[2].id)
        #expect(model.requestImmediateSwitch(to: try #require(model.progress?.items[3].id)))
        let observer = RecoveryR2Gate(); await runner.delayNewCurrent(after: oldID, gate: observer, progressOnly: true)
        try await old.complete(bytes)
        _ = await harness.transfer(3)
        await observer.waitForEntry() // auditing passed; new-current progress is held
        #expect(model.currentItemID == current)
        #expect(model.pendingSwitchTarget == nil)
        await observer.release(); await model.cancel()
    }

    @Test(arguments: [DownloadIssue.reselectRequired, .stateUnknown])
    func currentStopCannotDowngradeQueueSelectionFailureDuringClose(issue: DownloadIssue) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-r1-selection-close-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness(), close = RecoveryR2Gate()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock), clock: clock)
        let list = try await recoveryR2Read(runtime)
        let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: list.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        let source = RecoveryR1HistoryFailureSource(base: try await runtime.makeNativeDownloadSource(grant), issue: issue, close: close)
        let batch = ProbeBatchCoordinator(source: source, auditor: runtime, directory: try DownloadDirectory(root: root), clock: clock)
        try await batch.start(requests: list.entries.map { .init(session: list.session, entry: $0, candidate: .none) }, baseline: list)
        try await harness.transfer(1).complete(recoveryR2Payload())
        await close.waitForEntry() // Kit has appended its own failureHistory
        let saved = try recoveryR2Saved(await batch.reports().first), savedBytes = try Data(contentsOf: saved.location)
        let stopping = Task { try await batch.cancelCurrentDownload() }
        await batch.waitForRecoveryInterruptionForTesting()
        await close.release()
        do {
            try await stopping.value
            #expect(issue != .reselectRequired)
        } catch { #expect(issue == .reselectRequired && error as? ProbeBatchIssue == .reselectRequired) }
        await batch.waitUntilSettled()
        let result = await batch.snapshot()
        let expected: ProbeBatchIssue = issue == .reselectRequired ? .reselectRequired : .downloadFailed
        #expect(result.state == .paused(expected))
        #expect(result.progress.completedCount == 1 && result.progress.items[2].state == .waiting)
        #expect(await harness.count() == 1)
        #expect(try recoveryR2FormalFiles(root).count == 1 && Data(contentsOf: saved.location) == savedBytes)
        if issue == .reselectRequired {
            await #expect(throws: ProbeBatchIssue.reselectRequired) { try await batch.retryCurrentDownload() }
        }
        await batch.cancel()
        #expect(await batch.timings.records().filter { $0.phase == .batchEndToEnd }.count == 1)
        await runtime.disconnect()
    }
}

extension ProbeTargetSwitchTests {
    @Test func repeatedModelSwitchKeepsOriginalMonitorAndCanControlEachReceivingTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-r1-switch-twice-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock, count: 4), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let thirdID = try #require(model.progress?.items[2].id), fourthID = try #require(model.progress?.items[3].id)
        let saved = try recoveryR2Saved(model.reports.first), savedBytes = try Data(contentsOf: saved.location)
        #expect(model.requestImmediateSwitch(to: fourthID))
        let firstDone = RecoveryR1Signal<Bool>()
        let firstSwitch = Task { let value = await model.confirmImmediateSwitch(); await firstDone.publish(value); return value }
        let fourth = await harness.transfer(3)
        #expect(fourth.request.originalName == "sample-4")
        await clock.advance(.seconds(1)); try await fourth.partial(bytes)
        await recoveryR2Wait { model.progress?.items.first(where: { $0.id == fourthID })?.received == 16 }
        let firstAccepted = try? await recoveryR1Within { try await firstDone.wait() }
        #expect(firstAccepted == true)
        let requestedAgain = model.requestImmediateSwitch(to: thirdID)
        #expect(requestedAgain)
        guard firstAccepted == true, requestedAgain else {
            await model.cancel(); _ = await firstSwitch.value; return
        }
        let secondDone = RecoveryR1Signal<Bool>()
        let secondSwitch = Task { let value = await model.confirmImmediateSwitch(); await secondDone.publish(value); return value }
        let third = await harness.transfer(4)
        #expect(third.request.originalName == "sample-3")
        await clock.advance(.seconds(1)); try await third.partial(bytes)
        await recoveryR2Wait { model.progress?.items.first(where: { $0.id == thirdID })?.received == 16 }
        let secondAccepted = try? await recoveryR1Within { try await secondDone.wait() }
        #expect(secondAccepted == true && model.canStopCurrentDownload)
        guard secondAccepted == true else {
            await model.cancel(); _ = await firstSwitch.value; _ = await secondSwitch.value; return
        }
        try await old.lateGarbage(); try await fourth.lateGarbage(); try await third.complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .partial && model.progress?.completedCount == 2 && model.progress?.cancelledCount == 2)
        #expect(await harness.count() == 4)
        #expect(try recoveryR2FormalFiles(root).count == 2 && Data(contentsOf: saved.location) == savedBytes)
        await model.cancel(); _ = await firstSwitch.value; _ = await secondSwitch.value
    }
}
