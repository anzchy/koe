import Foundation
import Observation
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
@testable import KoeProbeCore

// Functional protocol simulator only. No CoreBluetooth, files, or user keys.
private actor RecoverySessionLink: SessionLink {
    nonisolated let generation: UUID
    private var responses: [Data]
    private let events = AsyncStream<ConnectionNotice>.makeStream()
    init(generation: UUID, card: AdvertisedCard) throws {
        self.generation = generation
        let payload = card.manufacturerData!
        let serial = Data("SYNTH-RECOVERY".utf8)
        var information: Data = Data([0x81])
        information.append(payload)
        information.append(contentsOf: [3])
        information.append(Data(repeating: 0, count: 14 - payload.count))
        var serialResponse: Data = Data([0x82])
        serialResponse.append(serial)
        serialResponse.append(Data(repeating: 0, count: 15 - serial.count))
        var challenge: Data = Data([0xc2, 1, 0])
        let nonce: Data = Data(0..<12)
        challenge.append(nonce)
        challenge.append(contentsOf: [0])
        var completion: Data = Data([0xc3, 1, 0, 1])
        completion.append(Data(repeating: 0, count: 12))
        let logical: [Data] = [information, serialResponse, challenge, completion]
        responses = try logical.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data, request: UUID) -> SendOutcome { .sent }
    func readAuthentication() throws -> GenerationPacket {
        guard !responses.isEmpty else { throw ConnectionIssue.invalidReply }
        return GenerationPacket(generation: generation, bytes: responses.removeFirst())
    }
    func writeControl(_ bytes: Data, request: UUID) -> SendOutcome { .sent }
    func notices() -> AsyncStream<ConnectionNotice> { events.stream }
    func close() { events.continuation.finish() }
}
private actor RecoveryConnectionAdapter: ConnectionAdapter {
    nonisolated let kind = ConnectionAdapterKind.synthetic
    private(set) var scans = 0
    private(set) var acquisitions = 0
    func availability() -> RadioAvailability { .available }
    func waitForAuthorization() -> RadioAvailability { .available }
    func scan(window: Duration, generation: UUID, report: @escaping @Sendable (ConnectionScanEvent) -> Void) {
        scans += 1
        // Each real synthetic discovery returns a new selection token, not an SN.
        let card = AdvertisedCard(name: "Get-Recovery-Synthetic", companyID: 0x544a,
            manufacturerData: Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5]))
        report(.started(generation: generation)); report(.discovered(generation: generation, card: card))
    }
    func connect(to card: AdvertisedCard, generation: UUID) throws -> any SessionLink {
        acquisitions += 1
        return try RecoverySessionLink(generation: generation, card: card)
    }
}
private struct RecoveryListing: ListingAdapter {
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 1) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        ListingWindowReply(request: request, notifications: [try Frame(command: 0x43,
            body: Data("1,synthetic-recovery,20260101000000,73;".utf8)).encoded()])
    }
}
private actor RecoveryModelRuntime: ProbeModelRuntime, ProbeNativeDownloadRunning {
    let adapter: RecoveryConnectionAdapter
    let sessions: SessionCoordinator
    private(set) var connectCalls = 0
    private(set) var lastConnectIssue: ConnectionIssue?
    private var nativeDisconnected = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    init() throws {
        let adapter = RecoveryConnectionAdapter()
        self.adapter = adapter; sessions = try SessionCoordinator(adapter: adapter)
    }
    func states() async -> AsyncStream<ConnectionStatus> { await sessions.states() }
    func currentSession() async throws -> SessionContext { try await sessions.currentSession() }
    func verify(_ context: SessionContext) async throws { try await sessions.verify(context) }
    func discover() async throws -> [AdvertisedCard] { try await sessions.discover() }
    func connect(_ id: UUID, device: String, transport: String) async throws {
        connectCalls += 1; lastConnectIssue = nil
        do {
            // Synthetic constants only; passed UI input is deliberately not cached.
            let keys = try SessionKeyMaterial(device: Data(repeating: 0x11, count: 16), transport: Data(repeating: 0x22, count: 16))
            _ = try await sessions.connect(to: id, keys: keys)
        } catch {
            lastConnectIssue = error as? ConnectionIssue
            throw error
        }
    }
    func refresh() async throws -> ListingReadResult {
        try await RecordingListing(sessions: sessions, adapter: RecoveryListing()).refresh()
    }
    func disconnect() async { await sessions.disconnect() }
    func waitForNativeDisconnect() async {
        if nativeDisconnected { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func releaseNativeCompletion() {
        released = true; let waiting = releaseWaiter; releaseWaiter = nil; waiting?.resume()
    }
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization,
                        update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot {
        // Matches acquireNativeDownload's logical-session drain while Model's
        // download.active is true, NOT a claim about hardware authentication.
        await sessions.disconnect()
        nativeDisconnected = true
        let waiting = enteredWaiters; enteredWaiters.removeAll()
        for continuation in waiting { continuation.resume() }
        if !released { await withCheckedContinuation { releaseWaiter = $0 } }
        var ledger = DownloadBatchLedger()
        let request = DownloadRequest(session: authorization.snapshot.session, entry: authorization.targets[0], candidate: .none)
        let id = try ledger.append(request)
        try ledger.update(id, state: .saved, received: request.entry.byteCount)
        let value = ProbeBatchSnapshot(state: .completed, progress: ledger.snapshot, currentItemID: nil,
            reports: [], beganAt: .zero, endedAt: .seconds(1))
        await update(.progress(value)); await update(.state(.completed))
        return value
    }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction,
                            update: @escaping @Sendable (ProbeBatchEvent) async -> Void) throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.busy }
    func cancelNativeBatch() async { await sessions.disconnect() }
}

// Deterministic property-change rendezvous, without sleeps/yield countdowns.
// Callers wait on an existing positive transition; RED assertions are separate.
@MainActor private final class RecoveryObservation {
    let predicate: @MainActor @Sendable () -> Bool
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ predicate: @escaping @MainActor @Sendable () -> Bool) { self.predicate = predicate }
    func wait() async {
        if predicate() { return }
        await withCheckedContinuation { continuation = $0; arm() }
    }
    private func arm() {
        guard continuation != nil else { return }
        let met = withObservationTracking { predicate() } onChange: { [weak self] in
            Task { @MainActor in self?.arm() }
        }
        if met { let waiting = continuation; continuation = nil; waiting?.resume() }
    }
}
@MainActor private func recoveryPresentation() async throws -> (ProbeModel, RecoveryModelRuntime) {
    let runtime = try RecoveryModelRuntime(), model = ProbeModel(runtime: runtime)
    model.confirmed = true
    await model.observe(); model.scan(); await model.waitForOperation()
    try #require(model.candidates.count == 1 && model.selected != nil)
    model.deviceKey = "synthetic-initial-device"; model.transportKey = "synthetic-initial-transport"
    model.connect(); await model.waitForOperation()
    try #require(await runtime.lastConnectIssue == nil) // fixture must authenticate before waiting on UI delivery
    await RecoveryObservation { model.ready }.wait()
    model.list(); await model.waitForOperation()
    try #require(model.summary.contains("当次清单完整"))
    return (model, runtime)
}
@MainActor private func completeSyntheticNativeBatch(_ model: ProbeModel, runtime: RecoveryModelRuntime) async throws {
    model.download.selected = [0]
    model.download.outputDirectory = URL(fileURLWithPath: "/synthetic/connect-recovery-output")
    model.download.targetsConfirmed = true; model.download.outputConfirmed = true
    try #require(model.download.canStart)
    model.download.start()
    await runtime.waitForNativeDisconnect()
    await RecoveryObservation { !model.ready }.wait()
    #expect(model.download.active) // disconnect was consumed before settlement
    await runtime.releaseNativeCompletion()
    await model.download.waitUntilSettled()
    try #require(!model.download.active && model.download.batchState == .completed)
}

@Suite @MainActor struct ProbeConnectRecoveryTests {
    @Test func actualCoordinatorRejectsDisconnectedCandidateWithoutAcquiringAnotherLink() async throws {
        let runtime = try RecoveryModelRuntime()
        let cards = try await runtime.discover()
        let card = try #require(cards.first)
        try await runtime.connect(card.id, device: "synthetic", transport: "synthetic")
        try #require(await runtime.adapter.acquisitions == 1)
        await runtime.disconnect()
        do {
            try await runtime.connect(card.id, device: "synthetic", transport: "synthetic")
            Issue.record("Disconnected discovery token unexpectedly accepted")
        } catch { #expect((error as? ConnectionIssue) == .invalidSelection) }
        #expect(await runtime.lastConnectIssue == .invalidSelection)
        #expect(await runtime.adapter.acquisitions == 1)
        let fresh = try await runtime.discover()
        let replacement = try #require(fresh.first)
        #expect(replacement.id != card.id)
        try await runtime.connect(replacement.id, device: "synthetic", transport: "synthetic")
        #expect(await runtime.adapter.acquisitions == 2)
    }
    @Test func readonlyDisconnectInvalidatesVisibleCandidateWithoutAutomaticRediscovery() async throws {
        let (model, runtime) = try await recoveryPresentation()
        let scans = await runtime.adapter.scans, connects = await runtime.connectCalls
        await runtime.disconnect()
        await RecoveryObservation { !model.ready }.wait()
        #expect(model.candidates.isEmpty && model.selected == nil)
        #expect(model.rows.isEmpty && model.download.available == nil)
        #expect(await runtime.adapter.scans == scans)
        #expect(await runtime.connectCalls == connects)
    }
    @Test func completedNativeBatchCannotLeaveAConnectableStaleCandidateOrConsumeRefill() async throws {
        let (model, runtime) = try await recoveryPresentation()
        try await completeSyntheticNativeBatch(model, runtime: runtime)
        #expect(model.candidates.isEmpty && model.selected == nil)
        let calls = await runtime.connectCalls, acquisitions = await runtime.adapter.acquisitions
        model.deviceKey = "synthetic-refilled-device"; model.transportKey = "synthetic-refilled-transport"
        model.connect(); await model.waitForOperation()
        #expect(await runtime.connectCalls == calls)
        #expect(await runtime.adapter.acquisitions == acquisitions)
        let retainedDevice = model.deviceKey == "synthetic-refilled-device"
        let retainedTransport = model.transportKey == "synthetic-refilled-transport"
        #expect(retainedDevice && retainedTransport)
        #expect(await runtime.lastConnectIssue == nil)
        #expect(!model.ready && model.rows.isEmpty && model.download.available == nil)
    }
    @Test(arguments: [false, true])
    func selectedTokenAbsentFromActualDiscoveryCannotReachRuntimeOrConsumeInput(hasFreshDiscovery: Bool) async throws {
        let runtime = try RecoveryModelRuntime(), model = ProbeModel(runtime: runtime)
        model.confirmed = true
        if hasFreshDiscovery {
            model.scan(); await model.waitForOperation()
            let oldToken = try #require(model.selected)
            await runtime.disconnect()
            model.scan(); await model.waitForOperation()
            try #require(model.candidates.count == 1 && model.selected != oldToken)
            model.selected = oldToken // public binding must not revive a previous discovery
        } else { model.selected = UUID() }
        model.deviceKey = "synthetic-unconsumed-device"; model.transportKey = "synthetic-unconsumed-transport"
        model.connect(); await model.waitForOperation()
        #expect(await runtime.connectCalls == 0)
        #expect(await runtime.adapter.acquisitions == 0)
        let retained = model.deviceKey == "synthetic-unconsumed-device" && model.transportKey == "synthetic-unconsumed-transport"
        #expect(retained)
        #expect(!model.ready)
    }
    @Test func explicitFreshDiscoveryAfterCompletedBatchCanConnectNormally() async throws {
        let (model, runtime) = try await recoveryPresentation()
        let previous = try #require(model.selected)
        try await completeSyntheticNativeBatch(model, runtime: runtime)
        model.scan(); await model.waitForOperation()
        let fresh = try #require(model.selected)
        #expect(fresh != previous && model.candidates.contains(where: { $0.id == fresh }))
        model.deviceKey = "synthetic-new-device"; model.transportKey = "synthetic-new-transport"
        model.connect(); await model.waitForOperation()
        try #require(await runtime.lastConnectIssue == nil)
        await RecoveryObservation { model.ready }.wait()
        #expect(await runtime.connectCalls == 2)
        #expect(await runtime.adapter.scans == 2)
        #expect(await runtime.adapter.acquisitions == 2)
        #expect(model.deviceKey.isEmpty && model.transportKey.isEmpty)
        #expect(model.rows.isEmpty) // connecting never reuses an old complete list
    }
    @Test func invalidSelectionPresentationIdentifiesStaleCandidateWithoutBlamingCredentials() {
        let text = ProbeModel.message(.invalidSelection)
        #expect(text.contains("候选") && text.contains("重新扫描"))
        #expect(text != ProbeModel.message(.interrupted))
        #expect(text != ProbeModel.message(.invalidCredential))
        #expect(!text.contains("synthetic-") && !text.contains("SYNTH-RECOVERY"))
    }
}
