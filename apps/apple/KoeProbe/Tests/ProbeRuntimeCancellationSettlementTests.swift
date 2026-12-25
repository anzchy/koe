import Foundation
import Testing
import KoeSession
import KoeTransport
import KoeDownload
@testable import KoeProbeCore

// Gates deliberately ignore cancellation, like a late platform completion. All
// readiness and ordering is signalled, never inferred from sleeps/yield counts.
private actor RuntimeSettlementGate {
    var entered = false
    var cancelled = false
    var released = false
    var entrants: [CheckedContinuation<Void, Never>] = []
    var cancellations: [CheckedContinuation<Void, Never>] = []
    var blocked: [CheckedContinuation<Void, Never>] = []
    func signal() {
        entered = true
        let pending = entrants; entrants = []; for c in pending { c.resume() }
    }
    func hold() async {
        signal()
        await withTaskCancellationHandler {
            if !released { await withCheckedContinuation { blocked.append($0) } }
        } onCancel: { Task { await self.markCancelled() } }
    }
    private func markCancelled() {
        cancelled = true
        let pending = cancellations; cancellations = []; for c in pending { c.resume() }
    }
    func waitUntilEntered() async { if !entered { await withCheckedContinuation { entrants.append($0) } } }
    func waitUntilCancelled() async { if !cancelled { await withCheckedContinuation { cancellations.append($0) } } }
    func release() {
        released = true
        let pending = blocked; blocked = []; for c in pending { c.resume() }
    }
}
private actor RuntimeSettlementHooks {
    var readGate: RuntimeSettlementGate?
    var savedOpenGate: RuntimeSettlementGate?
    let closeGate: RuntimeSettlementGate?
    let cancelled = RuntimeSettlementGate()
    init(closeGate: RuntimeSettlementGate? = nil) { self.closeGate = closeGate }
    func holdNextRead(_ gate: RuntimeSettlementGate) { readGate = gate }
    func holdNextSavedOpen(_ gate: RuntimeSettlementGate) { savedOpenGate = gate }
    func beforeSavedOpen() async {
        let gate = savedOpenGate; savedOpenGate = nil
        await gate?.hold()
    }
    func beforeRead() async {
        let gate = readGate; readGate = nil
        await gate?.hold()
    }
    func event(_ event: ProbeBatchEvent) async {
        if case .state(.cancelled) = event { await cancelled.signal() }
    }
}
private actor RuntimeSettlementConnection: BluetoothConnection {
    nonisolated let generation: UUID
    let base: any BluetoothConnection
    let hooks: RuntimeSettlementHooks
    var downloaded = false
    var closeWork: Task<Void, Never>?
    init(_ base: any BluetoothConnection, hooks: RuntimeSettlementHooks) {
        self.base = base; self.generation = base.generation; self.hooks = hooks
    }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome { try await base.writeAuthentication(bytes) }
    func readAuthentication() async throws -> BluetoothPacket { try await base.readAuthentication() }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        await hooks.beforeRead()
        return try await base.readOnlyWindow(command: command, body: body)
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        downloaded = true; return try await base.download(request)
    }
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart {
        downloaded = true; return try await base.download(request, onSubmitted: onSubmitted)
    }
    func notices() async -> AsyncStream<BluetoothNotice> { await base.notices() }
    func close() async {
        if let closeWork { await closeWork.value; return }
        let base = self.base, gate = downloaded ? hooks.closeGate : nil
        let work = Task { await gate?.hold(); await base.close() }
        closeWork = work; await work.value
    }
}
private actor RuntimeSettlementRadio: BluetoothRadio {
    let base = NativeRuntimeRadio(recordCount: 2)
    nonisolated let hooks: RuntimeSettlementHooks
    init(closeGate: RuntimeSettlementGate? = nil) { hooks = RuntimeSettlementHooks(closeGate: closeGate) }
    func availability() async -> BluetoothAvailability { await base.availability() }
    func waitForAuthorization() async -> BluetoothAvailability { await base.waitForAuthorization() }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        await base.scan(generation: generation, report: report)
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        if await base.ledger.counts().1 > 0 { await hooks.beforeSavedOpen() }
        return RuntimeSettlementConnection(try await base.connect(id: id, generation: generation), hooks: hooks)
    }
}
private func settlementAuthorization(_ runtime: ProbeRuntime, root: URL) async throws -> ProbeNativeDownloadAuthorization {
    let card = try #require(try await runtime.discover().first)
    // Public synthetic fixture keys; no owner configuration or hardware access.
    try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
    let list = try await runtime.refresh().snapshot
    return try ProbeNativeDownloadAuthorization(snapshot: list, targets: list.entries, outputDirectory: root,
        confirmedTargets: true, confirmedOutput: true)
}
private func assertRuntimeSettled(_ runtime: ProbeRuntime, snapshot: ProbeBatchSnapshot) async throws {
    #expect(snapshot.state == .cancelled)
    #expect(snapshot.endedAt != nil)
    #expect(snapshot.progress.completedCount == 1)
    #expect(snapshot.progress.cancelledCount == 1)
    #expect(snapshot.progress.items.last?.state == .cancelled)
    let report = await runtime.nativeTimingReport()
    #expect(report.batchState == .cancelled)
    #expect(report.issues.isEmpty)
    #expect(report.batch.rates.endToEndBytesPerSecond == snapshot.endToEndBytesPerSecond)
    let walls = await runtime.nativeTimingIntervals().filter { $0.phase == .batchEndToEnd }
    #expect(walls.count == 1)
    #expect(walls.first?.ended == snapshot.endedAt)
    #expect(walls.first?.began == snapshot.beganAt)
    guard case .saved(let copy) = snapshot.reports.first?.report.download else {
        Issue.record("Cancelled settlement lost the synthetic saved copy"); return
    }
    #expect(FileManager.default.fileExists(atPath: copy.location.path))
    #expect(copy.byteCount == 73)
}

@Suite struct ProbeRuntimeCancellationSettlementTests {
    @Test func monitorHeldAfterPausedSnapshotReturnsFinalCancellationRatherThanItsOldValue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-settlement-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = RuntimeSettlementRadio(), runtime = try ProbeRuntime(radio: radio)
        let grant = try await settlementAuthorization(runtime, root: root)
        await radio.base.ledger.setFault(.temporary)
        let gate = RuntimeSettlementGate(), openGate = RuntimeSettlementGate()
        await radio.hooks.holdNextSavedOpen(openGate)
        let run = Task {
            try await runtime.runNativeBatch(grant) { event in
                if case .auditing(_, .after) = event { await gate.hold() }
            }
        }
        // Hold the actual audit until its update callback has entered. Thus the
        // observer cannot miss this gate even if worker completion runs first.
        await openGate.waitUntilEntered(); await gate.waitUntilEntered()
        await openGate.release()
        // Baseline monitor captured the paused result before cancelling observer.
        await gate.waitUntilCancelled()
        await runtime.cancelNativeBatch()
        await gate.release()
        let result = try await run.value
        try await assertRuntimeSettled(runtime, snapshot: result)
        #expect(await radio.base.ledger.counts().1 == 1)
    }

    @Test func pausedRetentionControlCancellationReturnsOnlyAfterControlAndCancellationCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-recheck-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = RuntimeSettlementRadio(), runtime = try ProbeRuntime(radio: radio)
        let grant = try await settlementAuthorization(runtime, root: root)
        await radio.base.ledger.setFault(.temporary)
        let paused = try await runtime.runNativeBatch(grant) { _ in }
        #expect(paused.state == .paused(.auditUnavailable))
        let id = try #require(paused.reports.first?.id)
        let gate = RuntimeSettlementGate(); await radio.hooks.holdNextRead(gate)
        let control = Task { try await runtime.controlNativeBatch(.recheck(id), update: radio.hooks.event) }
        await gate.waitUntilEntered()
        let cancel = Task { await runtime.cancelNativeBatch() }
        await radio.hooks.cancelled.waitUntilEntered()
        await gate.release()
        // The returned snapshot must itself be settled, not merely converge later.
        let result = try await control.value
        await cancel.value
        try await assertRuntimeSettled(runtime, snapshot: result)
        #expect(await radio.base.ledger.counts().1 == 1)
    }

    @Test func runningCancellationPreservesSavedCopyAndSettlesRemainingItemsBeforeReturning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runtime-running-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = RuntimeSettlementGate(), radio = RuntimeSettlementRadio(closeGate: gate)
        let runtime = try ProbeRuntime(radio: radio)
        let grant = try await settlementAuthorization(runtime, root: root)
        let run = Task { try await runtime.runNativeBatch(grant, update: radio.hooks.event) }
        // DownloadQueue has validated and saved, but source.end is still held.
        await gate.waitUntilEntered()
        let first = Task { await runtime.cancelNativeBatch() }
        let second = Task { await runtime.cancelNativeBatch() }
        await radio.hooks.cancelled.waitUntilEntered()
        await gate.release()
        let result = try await run.value
        await first.value; await second.value
        try await assertRuntimeSettled(runtime, snapshot: result)
        #expect(await radio.base.ledger.counts().1 == 1)
    }
}
