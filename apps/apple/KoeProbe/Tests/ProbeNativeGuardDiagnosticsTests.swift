import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
@_spi(CardAccess) import KoeDownload
@testable import KoeProbeCore

enum NativeConsumerFault: Sendable { case none, stale, busy, unavailable, availability }
enum NativeConsumerPresentationCase: Sendable { case awaitingResume, identity, anomalous }
enum NativeConsumerStaleAction: Sendable { case control, revision, disconnect, newBatch }

private actor NativeConsumerGate {
    private var entered = false
    private var released = false
    private var registration: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true; registration?.resume(); registration = nil
        if !released { await withCheckedContinuation { pending = $0 } }
    }
    func waitForEntry() async { if !entered { await withCheckedContinuation { registration = $0 } } }
    func release() { released = true; pending?.resume(); pending = nil }
}

// Reuse the established native synthetic protocol peer and 73B fixture. This
// wrapper injects errors only at radio.connect, not in a replacement auditor.
private actor NativeConsumerRadio: BluetoothRadio {
    let base = NativeRuntimeRadio()
    private var fault: NativeConsumerFault
    private var threshold = 1
    private var lastGeneration: UUID?
    private var lastDiagnostic: BluetoothConnectionDiagnostic?
    private var diagnosticGate: NativeConsumerGate?
    private var connectGate: NativeConsumerGate?
    init(_ fault: NativeConsumerFault) { self.fault = fault }
    func configure(_ fault: NativeConsumerFault, afterDownloads: Int = 1) { self.fault = fault; threshold = afterDownloads }
    func holdNextDiagnostic(_ gate: NativeConsumerGate) { diagnosticGate = gate }
    func holdNextConnect(_ gate: NativeConsumerGate) { connectGate = gate }
    func downloadCount() async -> Int { await base.ledger.counts().1 }
    func availability() async -> BluetoothAvailability {
        if fault == .availability, await downloadCount() >= threshold { return .denied }
        return await base.availability()
    }
    func waitForAuthorization() async -> BluetoothAvailability { await base.waitForAuthorization() }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async {
        await base.scan(generation: generation, report: report)
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        lastGeneration = generation; lastDiagnostic = nil
        if let gate = connectGate { connectGate = nil; await gate.wait() }
        if await downloadCount() >= threshold {
            let value: (BluetoothFailure, BluetoothConnectionDiagnostic.Stage, BluetoothConnectionDiagnostic.Reason, BluetoothConnectionDiagnostic.Code)?
            switch fault {
            case .stale: value = (.staleGeneration, .acquire, .quarantinedPeer, .staleGeneration)
            case .busy: value = (.busy, .enqueue, .liveSlot, .busy)
            case .unavailable: value = (.unavailable, .preflight, .selectedMissing, .unavailable)
            default: value = nil
            }
            if let value {
                lastDiagnostic = BluetoothConnectionDiagnostic(stage: value.1, reason: value.2, errorCode: value.3,
                    connectSubmitted: false, lastRetireReason: .closeBarrierTimeout, elapsedMilliseconds: 3)
                throw value.0
            }
        }
        return try await base.connect(id: id, generation: generation)
    }
    func connectionDiagnostic(for generation: UUID) async -> BluetoothConnectionDiagnostic? {
        // Capture with the exact requested generation before delaying delivery.
        let value = lastGeneration == generation ? lastDiagnostic : nil
        if let gate = diagnosticGate { diagnosticGate = nil; await gate.wait() }
        return value
    }
}

// Pure presentation control for stronger reports; actual native radio/runtime
// propagation is covered separately above. No disk or device operation occurs.
private actor NativeConsumerPresentationRuntime: ProbeNativeDownloadRunning, ProbeNativeConnectionDiagnosing {
    let scenario: NativeConsumerPresentationCase
    private(set) var queries = 0
    init(_ scenario: NativeConsumerPresentationCase) { self.scenario = scenario }
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) throws -> ProbeBatchSnapshot {
        var ledger = DownloadBatchLedger()
        let request = DownloadRequest(session: authorization.snapshot.session, entry: authorization.targets[0], candidate: .none)
        let item = try ledger.append(request)
        try ledger.update(item, state: .saved, received: 73)
        let issue: ProbeBatchIssue? = scenario == .identity ? .identityChanged : scenario == .awaitingResume ? nil : .auditUnavailable
        let retention: RetentionStatus = scenario == .awaitingResume ? .present : scenario == .anomalous ? .anomalous : .unknown
        let copy = LocalCopy(location: URL(fileURLWithPath: "/synthetic/guard-copy"), byteCount: 73, contentDigest: "synthetic")
        let report = ProbeBatchItemReport(id: item, ordinal: 1, report: DownloadReport(download: .saved(copy), retention: RetentionResult(status: retention)), observations: [], issue: issue)
        return ProbeBatchSnapshot(state: .paused(issue ?? .awaitingUserResume), progress: ledger.snapshot, currentItemID: item, reports: [report], beganAt: .zero, endedAt: .seconds(1))
    }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.busy }
    func cancelNativeBatch() {}
    func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic? {
        queries += 1
        return BluetoothConnectionDiagnostic(stage: .acquire, reason: .quarantinedPeer, errorCode: .staleGeneration, connectSubmitted: false, lastRetireReason: nil, elapsedMilliseconds: 1)
    }
}

private func nativeConsumerRead(_ runtime: ProbeRuntime) async throws -> ListSnapshot {
    let card = try #require(try await runtime.discover().first)
    try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
    return try await runtime.refresh().snapshot
}
@MainActor private func nativeConsumerModel(_ runtime: ProbeRuntime, snapshot: ListSnapshot, root: URL) -> ProbeNativeDownloadModel {
    let model = ProbeNativeDownloadModel(runtime: runtime)
    nativeConsumerSelection(model, snapshot: snapshot, root: root)
    return model
}
@MainActor private func nativeConsumerSelection(_ model: ProbeNativeDownloadModel, snapshot: ListSnapshot, root: URL) {
    model.present(snapshot); model.selected = [0]; model.outputDirectory = root
    model.targetsConfirmed = true; model.outputConfirmed = true
}
@MainActor private func nativeConsumerSavedUnknown(_ model: ProbeNativeDownloadModel) throws -> ProbeBatchItemReport {
    let report = try #require(model.reports.first)
    #expect(report.outcome == .savedRetentionUnknown && report.report.retention.status == .unknown)
    guard case .saved(let copy) = report.report.download else { throw ProbeBatchIssue.downloadFailed }
    #expect(copy.byteCount == 73 && FileManager.default.fileExists(atPath: copy.location.path))
    #expect(model.active && !model.busy && model.canControl)
    return report
}

@Suite @MainActor struct ProbeNativeGuardDiagnosticsTests {
    @Test(arguments: [NativeConsumerFault.stale, .busy, .unavailable])
    func actualNativeBatchShowsGuardWithoutLosingSavedUnknownAndRecheckNeverDownloads(fault: NativeConsumerFault) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SYNTHETIC_GUARD_PRIVATE-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = NativeConsumerRadio(fault), runtime = try ProbeRuntime(radio: radio)
        let snapshot = try await nativeConsumerRead(runtime), model = nativeConsumerModel(runtime, snapshot: snapshot, root: root)
        model.start(); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
        let report = try nativeConsumerSavedUnknown(model)
        let expected: (BluetoothConnectionDiagnostic.Stage, BluetoothConnectionDiagnostic.Reason, BluetoothConnectionDiagnostic.Code)
        switch fault {
        case .stale: expected = (.acquire, .quarantinedPeer, .staleGeneration)
        case .busy: expected = (.enqueue, .liveSlot, .busy)
        default: expected = (.preflight, .selectedMissing, .unavailable)
        }
        let value = await runtime.nativeConnectionDiagnostic()
        #expect(value?.stage == expected.0 && value?.reason == expected.1 && value?.errorCode == expected.2)
        #expect(value?.connectSubmitted == false && value?.lastRetireReason == .closeBarrierTimeout)
        #expect(model.status.contains("已保存") && model.status.contains("留存待确认"))
        for field in ["native_connect", "stage=\(expected.0.rawValue)", "reason=\(expected.1.rawValue)", "code=\(expected.2.rawValue)", "submitted=false", "retire_last=close_barrier_timeout", "elapsed_ms=3"] {
            #expect(model.status.contains(field))
        }
        for marker in ["SYNTHETIC_GUARD_PRIVATE", "SYNTHETIC-01", "sample", "/private/", ".ogg", String(repeating: "11", count: 16), String(repeating: "22", count: 16)] {
            #expect(!model.status.contains(marker))
        }
        let before = await runtime.nativeTimingReport()
        #expect(before.batch.failedConnectionCount == 2)
        #expect(await radio.downloadCount() == 1)
        model.control(.recheck(report.id)); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
        let after = try nativeConsumerSavedUnknown(model), timing = await runtime.nativeTimingReport()
        #expect(after.report.download == report.report.download)
        #expect(timing.batch.failedConnectionCount == 4)
        #expect(timing.batch.connectionCount == (before.batch.connectionCount ?? -2) + 2)
        #expect(await radio.downloadCount() == 1)
        #expect(model.status.contains("reason=\(expected.1.rawValue)"))
        await model.cancel()
    }

    @Test func availabilityBeforeTimingDoesNotCreateMeasuredConnectionFailureOrInventGuard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SYNTHETIC_GUARD_AVAIL-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = NativeConsumerRadio(.availability), runtime = try ProbeRuntime(radio: radio)
        let snapshot = try await nativeConsumerRead(runtime), model = nativeConsumerModel(runtime, snapshot: snapshot, root: root)
        model.start(); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
        _ = try nativeConsumerSavedUnknown(model)
        #expect(await runtime.nativeTimingReport().batch.failedConnectionCount == 0)
        #expect(await runtime.nativeConnectionDiagnostic() == nil)
        #expect(model.status.contains("native_connect=not_measured"))
        #expect(model.status.contains("已保存") && model.status.contains("留存待确认"))
        #expect(!model.status.contains("reason=") && !model.status.contains("code="))
        await model.cancel()
    }

    @Test func busyBeforeOpeningDoesNotAddConnectionSample() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SYNTHETIC_GUARD_BUSY-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = NativeConsumerRadio(.none), runtime = try ProbeRuntime(radio: radio)
        let snapshot = try await nativeConsumerRead(runtime)
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        _ = try await runtime.makeNativeDownloadSource(grant)
        let gate = NativeConsumerGate(); await radio.holdNextConnect(gate)
        let opening = Task { try await runtime.acquireNativeDownload(grant) }
        await gate.waitForEntry()
        let before = await runtime.nativeTimingIntervals().filter { $0.phase == .connection }
        await #expect(throws: ProbeNativeDownloadFailure.busy) { try await runtime.snapshot() }
        let after = await runtime.nativeTimingIntervals().filter { $0.phase == .connection }
        #expect(after == before)
        #expect(await runtime.nativeConnectionDiagnostic() == nil)
        await gate.release()
        let lease = try await opening.value
        await lease.connection.close(); await runtime.releaseNativeDownload(grant, generation: lease.connection.generation)
        #expect(await radio.downloadCount() == 0)
        await runtime.disconnect()
    }

    @Test func legacyRadioHasNoDiagnosticAndUIReportsNotMeasuredWithoutGuessing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SYNTHETIC_GUARD_LEGACY-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = NativeRuntimeRadio(), runtime = try ProbeRuntime(radio: radio)
        let snapshot = try await nativeConsumerRead(runtime)
        await radio.ledger.setFault(.temporary)
        let model = nativeConsumerModel(runtime, snapshot: snapshot, root: root)
        model.start(); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
        _ = try nativeConsumerSavedUnknown(model)
        #expect(await runtime.nativeConnectionDiagnostic() == nil)
        #expect(model.status.contains("native_connect=not_measured"))
        #expect(model.status.contains("已保存") && model.status.contains("留存待确认"))
        #expect(!model.status.contains("code=") && !model.status.contains("quarantined_peer"))
        #expect(await radio.ledger.counts().1 == 1)
        #expect(await runtime.nativeTimingReport().batch.failedConnectionCount == 1)
        await model.cancel()
    }

    @Test(arguments: [NativeConsumerStaleAction.control, .revision, .disconnect, .newBatch])
    func delayedDiagnosticCannotOverwriteNewControlRevisionDisconnectOrBatch(action: NativeConsumerStaleAction) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SYNTHETIC_GUARD_STALE-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = NativeConsumerRadio(.stale), runtime = try ProbeRuntime(radio: radio)
        let snapshot = try await nativeConsumerRead(runtime), model = nativeConsumerModel(runtime, snapshot: snapshot, root: root)
        let gate = NativeConsumerGate(); await radio.holdNextDiagnostic(gate)
        model.start(); await model.waitUntilSettled()
        let report = try nativeConsumerSavedUnknown(model)
        let delivery = model.connectionDiagnosticDeliveryForTesting()
        #expect(delivery != nil)
        // A missing compiling seam must fail RED without awaiting an impossible
        // getter registration. Release all synthetic gates before cleanup.
        guard let delivery else { await gate.release(); await model.cancel(); return }
        await gate.waitForEntry()
        #expect(!model.busy) // diagnostic delivery must not block pause/control
        switch action {
        case .control:
            await radio.configure(.busy)
            model.control(.recheck(report.id)); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
            #expect(model.status.contains("reason=live_slot"))
            #expect(await radio.downloadCount() == 1)
        case .revision:
            model.control(.retry); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
            #expect(model.status.contains("副本已完整保存"))
            #expect(await radio.downloadCount() == 1)
        case .disconnect: await model.cancel()
        case .newBatch:
            await model.cancel(); await radio.configure(.none)
            let fresh = try await nativeConsumerRead(runtime)
            nativeConsumerSelection(model, snapshot: fresh, root: root.appendingPathComponent("next"))
            await radio.configure(.unavailable, afterDownloads: 2)
            model.start(); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
            _ = try nativeConsumerSavedUnknown(model)
            #expect(model.status.contains("reason=selected_missing"))
            #expect(await radio.downloadCount() == 2)
        }
        let current = model.status
        await gate.release(); await delivery.value
        #expect(model.status == current)
        if action != .disconnect { await model.cancel() }
    }

    @Test(arguments: [NativeConsumerPresentationCase.awaitingResume, .identity, .anomalous])
    func passedRetentionDoesNotInventFailureAndStrongReportsSurviveDiagnosticPresentation(scenario: NativeConsumerPresentationCase) async {
        let runtime = NativeConsumerPresentationRuntime(scenario), model = ProbeNativeDownloadModel(runtime: runtime)
        nativeConsumerSelection(model, snapshot: probeDownloadFixture().0, root: URL(fileURLWithPath: "/synthetic/guard-output"))
        model.start(); await model.waitUntilSettled(); await model.waitForConnectionDiagnostic()
        #expect(model.reports.count == 1 && model.active && !model.busy)
        switch scenario {
        case .awaitingResume:
            #expect(await runtime.queries == 0)
            #expect(!model.status.contains("native_connect"))
        case .identity:
            #expect(model.status.contains("已保存") && model.status.contains("设备身份或固件证据冲突"))
            #expect(!model.status.contains("留存待确认"))
        case .anomalous:
            #expect(model.status.contains("已保存") && model.status.contains("原件状态异常"))
            #expect(!model.status.contains("留存待确认"))
        }
        await model.cancel()
    }

    @Test func runtimeRejectsGetterCapturedBeforeANewerNativeAttemptOrDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SYNTHETIC_GUARD_RUNTIME-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let radio = NativeConsumerRadio(.stale), runtime = try ProbeRuntime(radio: radio)
        let snapshot = try await nativeConsumerRead(runtime)
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        let result = try await runtime.runNativeBatch(grant) { _ in }
        let report = try #require(result.reports.first)
        let visible = await runtime.nativeConnectionDiagnostic()
        #expect(visible?.reason == .quarantinedPeer)
        guard visible != nil else { await runtime.cancelNativeBatch(); return }
        for disconnect in [false, true] {
            let gate = NativeConsumerGate(); await radio.holdNextDiagnostic(gate)
            let reading = Task { await runtime.nativeConnectionDiagnostic() }
            await gate.waitForEntry()
            if disconnect { await runtime.disconnect() }
            else { _ = try await runtime.controlNativeBatch(.recheck(report.id)) { _ in } }
            await gate.release()
            #expect(await reading.value == nil)
        }
        #expect(await radio.downloadCount() == 1)
        await runtime.cancelNativeBatch()
    }
}
