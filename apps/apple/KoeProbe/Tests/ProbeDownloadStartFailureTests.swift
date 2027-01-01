import Foundation
import Testing
@_spi(CardAccess) import KoeSession
import KoeDownload
import KoeProtocol
import KoeTransport
import KoeTestSupport
@testable import KoeProbeCore

private enum ModelStartFailure: Sendable, CaseIterable { case disconnected, missingCredential, outputUnavailable }
private enum ModelStartMode: Sendable { case failure(ModelStartFailure), result(ProbeBatchState), hold }
private actor StartFailureRuntime: ProbeNativeDownloadRunning, ProbeModelRuntime {
    let session: SessionContext
    let card = AdvertisedCard(id: UUID(), name: "Get-Synthetic", companyID: 0x544a, manufacturerData: nil)
    let statesChannel = AsyncStream<ConnectionStatus>.makeStream()
    var mode: ModelStartMode
    var runCount = 0, controlCount = 0, scans = 0, connects = 0
    var callbacks: [Int: @Sendable (ProbeBatchEvent) async -> Void] = [:]
    var pending: [Int: CheckedContinuation<ProbeBatchSnapshot, any Error>] = [:]
    init(session: SessionContext, mode: ModelStartMode) { self.session = session; self.mode = mode }
    func counts() -> (Int,Int,Int,Int) { (runCount, controlCount, scans, connects) }
    func holding(_ index: Int) -> Bool { pending[index] != nil }
    func states() -> AsyncStream<ConnectionStatus> { statesChannel.stream }
    func currentSession() -> SessionContext { session }
    func verify(_ expected: SessionContext) throws { guard expected == session else { throw SessionFailure.staleSession } }
    func discover() -> [AdvertisedCard] { scans += 1; return [card] }
    func connect(_ id: UUID, device: String, transport: String) {
        connects += 1; statesChannel.continuation.yield(.ready)
    }
    func refresh() throws -> ListingReadResult { throw SessionFailure.unavailable }
    func disconnect() {}
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                        update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        runCount += 1; let index = runCount; callbacks[index] = update
        switch mode {
        case .failure(let reason):
            switch reason {
            case .disconnected: throw ConnectionIssue.notReady
            case .missingCredential: throw ConnectionIssue.missingCredential
            case .outputUnavailable: throw DownloadIssue.storageFailure
            }
        case .result(let state): return makeSnapshot(authorization, state: state)
        case .hold: return try await withCheckedThrowingContinuation { pending[index] = $0 }
        }
    }
    private func makeSnapshot(_ authorization: ProbeNativeDownloadAuthorization, state: ProbeBatchState) -> ProbeBatchSnapshot {
        var ledger = DownloadBatchLedger()
        for entry in authorization.targets { _ = try? ledger.append(DownloadRequest(session: authorization.snapshot.session, entry: entry, candidate: .none)) }
        return ProbeBatchSnapshot(state: state, progress: ledger.snapshot, currentItemID: ledger.items.first?.id,
                                  reports: [], beganAt: .zero, endedAt: .seconds(1))
    }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction,
                            update: @escaping @Sendable (ProbeBatchEvent) async -> Void) throws -> ProbeBatchSnapshot {
        controlCount += 1
        throw ProbeBatchIssue.auditUnavailable
    }
    func cancelNativeBatch() {
        let waiting = pending; pending.removeAll()
        for continuation in waiting.values { continuation.resume(throwing: CancellationError()) }
    }
    func oldFailureEvent(_ index: Int) async { await callbacks[index]?(.state(.paused(.downloadFailed))) }
}
@MainActor private func configureStart(_ model: ProbeNativeDownloadModel, snapshot: ListSnapshot) {
    model.present(snapshot); model.selected = [0]; model.outputDirectory = URL(fileURLWithPath: "/synthetic/output")
    model.targetsConfirmed = true; model.outputConfirmed = true
}
@MainActor private func startFailureEventually(_ predicate: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await predicate()) {
        if .now >= deadline { throw DownloadTestModelTimeout() }
        await Task.yield()
    }
}
private struct DownloadTestModelTimeout: Error {}

@Suite @MainActor private struct ProbeDownloadStartFailureTests {
    @Test(arguments: ModelStartFailure.allCases)
    func thrownStartupEndsTheUnrecoverableBatchAndRestoresReadOnlyOperations(reason: ModelStartFailure) async throws {
        let (snapshot, _) = probeDownloadFixture()
        let runtime = StartFailureRuntime(session: snapshot.session, mode: .failure(reason))
        let parent = ProbeModel(runtime: runtime)
        parent.confirmed = true; await parent.observe()
        configureStart(parent.download, snapshot: snapshot)
        parent.download.start(); await parent.download.waitUntilSettled()
        #expect(!parent.download.active && !parent.download.busy)
        #expect(parent.download.batchState == .idle)
        #expect(!parent.download.canControl)
        #expect(parent.download.available == nil && parent.download.selected.isEmpty)
        #expect(!parent.download.targetsConfirmed && !parent.download.outputConfirmed && !parent.download.canStart)
        parent.scan(); await parent.waitForOperation()
        #expect(await runtime.counts().2 == 1)
        parent.deviceKey = String(repeating: "11", count: 16); parent.transportKey = String(repeating: "22", count: 16)
        parent.connect(); await parent.waitForOperation()
        #expect(await runtime.counts().3 == 1)
        await parent.cancel()
    }

    @Test func controlFailureKeepsTheExistingLegalPausedBatch() async throws {
        let (snapshot, _) = probeDownloadFixture()
        let runtime = StartFailureRuntime(session: snapshot.session, mode: .result(.paused(.downloadFailed)))
        let model = ProbeNativeDownloadModel(runtime: runtime)
        configureStart(model, snapshot: snapshot); model.start(); await model.waitUntilSettled()
        #expect(model.active && !model.busy && model.canControl)
        model.control(.retry); await model.waitUntilSettled()
        #expect(await runtime.counts().1 == 1)
        #expect(model.active && !model.busy && model.batchState == .paused(.downloadFailed) && model.canControl)
        await model.cancel()
    }

    @Test(arguments: [ProbeBatchState.running, .completed, .partial, .cancelled])
    func runningAndTerminalStatesNeverOfferControls(state: ProbeBatchState) async throws {
        let (snapshot, _) = probeDownloadFixture()
        let runtime = StartFailureRuntime(session: snapshot.session, mode: .result(state))
        let model = ProbeNativeDownloadModel(runtime: runtime)
        configureStart(model, snapshot: snapshot); model.start(); await model.waitUntilSettled()
        #expect(!model.canControl)
        model.control(.retry); model.control(.skip); model.control(.resume); model.control(.recheck(UUID()))
        #expect(await runtime.counts().1 == 0)
        await model.cancel()
    }

    @Test func startingAndLateOldFailureCannotAffectANewBatch() async throws {
        let (snapshot, _) = probeDownloadFixture()
        let runtime = StartFailureRuntime(session: snapshot.session, mode: .hold)
        let model = ProbeNativeDownloadModel(runtime: runtime)
        configureStart(model, snapshot: snapshot); model.start()
        try await startFailureEventually { await runtime.holding(1) }
        #expect(model.active && model.busy && !model.canControl)
        await model.cancel() // the old catch drains with an invalidated operation token
        configureStart(model, snapshot: snapshot); model.start()
        try await startFailureEventually { await runtime.holding(2) }
        let before = model.status
        await runtime.oldFailureEvent(1)
        #expect(model.active && model.busy && model.batchState == .running && !model.canControl)
        #expect(model.status == before && model.available?.session == snapshot.session)
        await model.cancel()
    }
}

// Exercise the real runtime preflight rather than mirroring its error mapping.
private actor StartupBoundaryRadio: BluetoothRadio {
    nonisolated let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5]))
    var scans = 0
    var downloadAttempts = 0
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        scans += 1; report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection {
        guard id == card.id else { throw BluetoothFailure.unavailable }
        return try StartupBoundaryPhysical(generation: generation, radio: self)
    }
    func noteDownload() { downloadAttempts += 1 }
}
private actor StartupBoundaryPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    let radio: StartupBoundaryRadio
    var replies: [Data]
    var closed = false
    let channel = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, radio: StartupBoundaryRadio) throws {
        self.generation = generation; self.radio = radio
        let serial = Data("SYNTHETIC-01".utf8)
        let information = Data([UInt8(0x81),0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5,3,0,0,0])
        let identity = Data([UInt8(0x82)]) + serial + Data(repeating: 0, count: 15 - serial.count)
        let challenge = Data([UInt8(0xc2),1,0]) + Data((0..<12).map(UInt8.init)) + Data([0])
        let plaintexts: [Data] = [
            information, identity, challenge,
            Data([0xc3,1,0,1]) + Data(repeating: 0, count: 12)
        ]
        replies = try plaintexts.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) throws -> SendOutcome {
        guard !closed, bytes.count == 16 else { throw BluetoothFailure.invalidAuthentication }
        return .sent
    }
    func readAuthentication() throws -> BluetoothPacket {
        guard !closed, !replies.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: replies.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !closed, replies.isEmpty else { throw BluetoothFailure.disconnected }
        let content = command == 0x42 ? Data([1,0,0,0,1,0,0,0,7,8,9,10]) : Data("1,synthetic,20260101000000,73;".utf8)
        return [try Frame(command: command, body: content).encoded()]
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        await radio.noteDownload()
        let vector = try #require(probeBatchContract().downloads.first { $0.id == "normal" })
        let stream = AsyncThrowingStream<BluetoothDownloadEvent, any Error>.makeStream()
        for hex in vector.notifications {
            stream.continuation.yield(.packet(generation: generation, attempt: request.attempt, bytes: try SyntheticHex.decode(hex)))
        }
        close()
        stream.continuation.yield(.windowEnded(generation: generation, attempt: request.attempt))
        stream.continuation.finish()
        return BluetoothDownloadStart(outcome: .sent, events: stream.stream)
    }
    func notices() -> AsyncStream<BluetoothNotice> { channel.stream }
    func close() { closed = true; channel.continuation.yield(.disconnected); channel.continuation.finish() }
}

@Suite @MainActor private struct ProbeDownloadRealStartupBoundaryTests {
    @Test(arguments: ModelStartFailure.allCases)
    func realRuntimePreflightFailureReleasesBothDownloadAndReadOnlyUI(reason: ModelStartFailure) async throws {
        let radio = StartupBoundaryRadio(), vault = ProbeCredentials()
        let runtime = try ProbeRuntime(radio: radio, credentials: vault)
        let parent = ProbeModel(runtime: runtime)
        parent.confirmed = true; await parent.observe()
        parent.scan(); await parent.waitForOperation()
        parent.deviceKey = String(repeating: "11", count: 16); parent.transportKey = String(repeating: "22", count: 16)
        parent.connect(); await parent.waitForOperation()
        try await startFailureEventually { parent.ready }
        parent.list(); await parent.waitForOperation()
        let original = try #require(parent.download.available)
        #expect(original.completeness == .complete)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-startup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let sentinel = root.appendingPathComponent("existing-synthetic-copy")
        let preserved = Data("synthetic-preserved-copy".utf8)
        try preserved.write(to: sentinel)
        parent.download.selected = [0]; parent.download.outputDirectory = root.appendingPathComponent("output")
        parent.download.targetsConfirmed = true; parent.download.outputConfirmed = true
        switch reason {
        case .disconnected:
            await runtime.sessions.disconnect()
            try await startFailureEventually { !parent.ready }
            parent.download.present(original)
            parent.download.selected = [0]; parent.download.targetsConfirmed = true; parent.download.outputConfirmed = true
        case .missingCredential: await vault.clear()
        case .outputUnavailable: parent.download.outputDirectory = sentinel.appendingPathComponent("uncreatable"); parent.download.outputConfirmed = true
        }
        parent.download.start(); await parent.download.waitUntilSettled()
        if case .outputUnavailable = reason {
            // The real runtime returns a recoverable paused queue for a disk
            // failure; this is not a thrown startup/preflight error.
            #expect(parent.download.active && !parent.download.busy)
            #expect(parent.download.batchState == .paused(.downloadFailed) && parent.download.canControl)
            #expect(try Data(contentsOf: sentinel) == preserved)
            #expect(await radio.downloadAttempts == 1)
            #expect(parent.download.reports.first?.report.download == .failed(.storageFailure))
            await parent.cancel()
            #expect(!parent.download.active && !parent.download.busy && !parent.download.canControl)
            return
        }
        #expect(!parent.download.active && !parent.download.busy && parent.download.batchState == .idle)
        #expect(!parent.download.canControl && !parent.download.canStart)
        #expect(parent.download.available == nil && parent.download.selected.isEmpty)
        #expect(!parent.download.targetsConfirmed && !parent.download.outputConfirmed)
        #expect(!parent.busy && !parent.ready) // Same conditions used by App scan/connect buttons.
        #expect(try Data(contentsOf: sentinel) == preserved)
        #expect(await radio.downloadAttempts == 0)
        let previousScans = await radio.scans
        parent.scan(); await parent.waitForOperation()
        #expect(await radio.scans == previousScans + 1)
        parent.deviceKey = String(repeating: "11", count: 16); parent.transportKey = String(repeating: "22", count: 16)
        parent.connect(); await parent.waitForOperation()
        try await startFailureEventually { parent.ready }
        parent.list(); await parent.waitForOperation()
        #expect(parent.download.available?.completeness == .complete)
        #expect(!parent.download.canStart) // A new read never restores old confirmations.
        await parent.cancel()
    }
}
