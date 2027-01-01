import Foundation
import Testing
import KoeProtocol
@_spi(CardAccess) import KoeSession
import KoeTransport
import KoeDownload
import KoeTestSupport
@testable import KoeProbeCore

enum NativeRuntimeAuditFault: Sendable { case none, serial, firmware, manufacturer, temporary }

actor NativeRuntimeLedger {
    var opened: [UUID] = []
    var downloads: [BluetoothDownloadRequest] = []
    var controls: [UInt16] = []
    var fault: NativeRuntimeAuditFault = .none
    var opensAfterSave = 0
    var authenticationReadsAfterSave = 0
    var transientConsumed = false
    var commandAt: Duration?
    func submitted(at: Duration) { commandAt = at }
    func submissionTime() -> Duration? { commandAt }
    func setFault(_ fault: NativeRuntimeAuditFault) { self.fault = fault }
    func connectionFault() -> NativeRuntimeAuditFault {
        guard !downloads.isEmpty else { return .none }
        if fault == .temporary {
            if transientConsumed { return .none }; transientConsumed = true
        }
        return fault
    }
    func readAuthentication() { if !downloads.isEmpty { authenticationReadsAfterSave += 1 } }
    func auditCounts() -> (opened: Int, reads: Int) { (opensAfterSave, authenticationReadsAfterSave) }
    func open(_ id: UUID) { opened.append(id); if !downloads.isEmpty { opensAfterSave += 1 } }
    func command(_ value: UInt16) { controls.append(value) }
    func download(_ request: BluetoothDownloadRequest) { downloads.append(request) }
    func counts() -> (Int, Int, Int) { (opened.count, downloads.count, controls.count) }
}
actor NativeRuntimePhysical: BluetoothConnection {
    nonisolated let generation: UUID
    let ledger: NativeRuntimeLedger
    let recordCount: Int
    let clock: (any NativeCaptureTestClock)?
    let authDelay: Duration
    let manual: Bool
    var authAdvanced = false
    var input: (BluetoothDownloadRequest, AsyncThrowingStream<BluetoothDownloadEvent, Error>.Continuation)?
    func inputReady() -> Bool { input != nil }
    func send(_ bytes: Data) {
        if let (request,c) = input { c.yield(.packet(generation: generation, attempt: request.attempt, bytes: bytes)) }
    }
    func finishInput() {
        guard let (request,c) = input else { return }; input = nil; close()
        c.yield(.windowEnded(generation: generation, attempt: request.attempt)); c.finish()
    }
    var replies: [Data]
    var used = false
    var closed = false
    let notice = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, ledger: NativeRuntimeLedger, recordCount: Int = 1, fault: NativeRuntimeAuditFault = .none, clock: (any NativeCaptureTestClock)? = nil, authDelay: Duration = .zero, manual: Bool = false) throws {
        self.generation = generation; self.ledger = ledger; self.recordCount = recordCount; self.clock = clock; self.authDelay = authDelay; self.manual = manual
        let layout = Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5])
        let serial = Data((fault == .serial ? "SYNTHETIC-02" : "SYNTHETIC-01").utf8)
        var information = Data([UInt8(0x81)]) + layout + Data([3,0,0,0])
        if fault == .firmware { information[11] ^= 1 }
        if fault == .manufacturer { information[1] ^= 1 }
        let identity = Data([UInt8(0x82)]) + serial + Data(repeating: 0, count: 15 - serial.count)
        let challenge = Data([UInt8(0xc2),1,0]) + Data((0..<12).map(UInt8.init)) + Data([0])
        let completion = Data([UInt8(0xc3),1,0,1]) + Data(repeating: 0, count: 12)
        let blocks: [Data] = [information, identity, challenge, completion]
        replies = try blocks.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) throws -> SendOutcome { guard !closed, bytes.count == 16 else { throw BluetoothFailure.invalidAuthentication }; return .sent }
    func readAuthentication() async throws -> BluetoothPacket {
        if !authAdvanced { authAdvanced = true; await clock?.advance(authDelay) }
        await ledger.readAuthentication()
        guard !closed, !replies.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: replies.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !used, !closed, replies.isEmpty else { throw BluetoothFailure.busy }
        used = true; await ledger.command(command)
        let rows = (1...recordCount).map { "\($0),\(recordCount == 1 ? "sample" : "sample-\($0)"),20260101000000,73;" }.joined()
        let count = (0..<4).map { UInt8(truncatingIfNeeded: UInt32(recordCount) >> ($0 * 8)) }
        let bytes = command == 0x42 ? Data(count + [1,0,0,0,7,8,9,10]) : Data(rows.utf8)
        return [try Frame(command: command, body: bytes).encoded()]
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart { try await performDownload(request, onSubmitted: nil) }
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart { try await performDownload(request, onSubmitted: onSubmitted) }
    private func performDownload(_ request: BluetoothDownloadRequest, onSubmitted: (@Sendable (ContinuousClock.Instant) async -> Void)?) async throws -> BluetoothDownloadStart {
        guard !used, !closed, replies.isEmpty, request.generation == generation else { throw BluetoothFailure.busy }
        used = true; await ledger.download(request)
        if let clock { await ledger.submitted(at: clock.elapsed()) }
        let moment = ContinuousClock.now
        await clock?.markSubmission(moment)
        await onSubmitted?(moment)
        if manual {
            let stream = AsyncThrowingStream<BluetoothDownloadEvent, Error>.makeStream()
            input = (request,stream.continuation)
            return BluetoothDownloadStart(outcome: .sent, events: stream.stream)
        }
        var file = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        for _ in 0..<5 { file.deleteLastPathComponent() }
        let contract = try ReceiveContract.load(from: file.appendingPathComponent("contracts/p0/v1/receive.json"))
        let vector = try #require(contract.downloads.first { $0.id == "normal" })
        let stream = AsyncThrowingStream<BluetoothDownloadEvent, Error>.makeStream()
        for bytes in vector.notifications { stream.continuation.yield(.packet(generation: generation, attempt: request.attempt, bytes: try SyntheticHex.decode(bytes))) }
        close() // synthetic physical barrier precedes window end
        stream.continuation.yield(.windowEnded(generation: generation, attempt: request.attempt)); stream.continuation.finish()
        return BluetoothDownloadStart(outcome: .sent, events: stream.stream)
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func close() { closed = true; notice.continuation.yield(.disconnected); notice.continuation.finish() }
}
actor NativeRuntimeRadio: BluetoothRadio {
    let ledger = NativeRuntimeLedger()
    let recordCount: Int
    let clock: (any NativeCaptureTestClock)?
    let connectDelay: Duration
    let authDelay: Duration
    let manual: Bool
    let scanDelay: Duration
    let permissionDelay: Duration
    var permissionPending: Bool
    var physicals: [NativeRuntimePhysical] = []
    var failedConnectionsRemaining = 0
    func failConnections(_ count: Int) { failedConnectionsRemaining = count }
    func manualPhysical() async -> NativeRuntimePhysical? {
        for value in physicals { if await value.inputReady() { return value } }; return nil
    }
    init(recordCount: Int = 1, clock: (any NativeCaptureTestClock)? = nil, connectDelay: Duration = .zero, authDelay: Duration = .zero, manual: Bool = false, scanDelay: Duration = .zero, permissionDelay: Duration = .zero, permissionPending: Bool = false) {
        self.scanDelay = scanDelay; self.permissionDelay = permissionDelay; self.permissionPending = permissionPending
        self.recordCount = recordCount; self.clock = clock; self.connectDelay = connectDelay; self.authDelay = authDelay; self.manual = manual
    }
    nonisolated let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a, manufacturerData: Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5]))
    func availability() -> BluetoothAvailability { permissionPending ? .pending : .available }
    func waitForAuthorization() async -> BluetoothAvailability {
        await clock?.advance(permissionDelay); permissionPending = false; return .available
    }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async {
        report(.started(generation)); await clock?.advance(scanDelay); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        guard id == card.id else { throw BluetoothFailure.unavailable }
        await clock?.advance(connectDelay)
        await ledger.open(generation)
        if failedConnectionsRemaining > 0 { failedConnectionsRemaining -= 1; throw BluetoothFailure.unavailable }
        let fault = await ledger.connectionFault()
        if fault == .temporary { throw BluetoothFailure.unavailable }
        let physical = try NativeRuntimePhysical(generation: generation, ledger: ledger, recordCount: recordCount, fault: fault, clock: clock, authDelay: authDelay, manual: manual)
        physicals.append(physical); return physical
    }
}
@Suite struct ProbeNativeDownloadRuntimeTests {
    @Test func realRuntimeSourceAndPeerCoordinatorPerformOneDownloadBetweenAllAuditBarriers() async throws {
        let radio = NativeRuntimeRadio(), vault = ProbeCredentials()
        let runtime = try ProbeRuntime(radio: radio, credentials: vault)
        let cards = try await runtime.discover(), card = try #require(cards.first)
        try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        let snapshot = try await runtime.refresh().snapshot
        let row = try #require(snapshot.entries.first)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-native-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        #expect(await radio.ledger.counts().1 == 0)
        let result = try await runtime.runNativeBatch(grant) { _ in }
        #expect(result.state == .completed)
        #expect(result.reports.count == 1)
        #expect(result.reports.first?.outcome == .downloadSucceeded)
        #expect(result.reports.first?.observations.map(\.point) == [.before, .after, .reconnected])
        #expect(await radio.ledger.counts().1 == 1)
        let timings = await runtime.nativeTimingIntervals()
        #expect(timings.filter { $0.phase == .connection }.count == 14)
        #expect(timings.filter { $0.phase == .authentication }.count == 14)
        #expect(timings.filter { $0.phase == .connection }.allSatisfy { $0.succeeded == true })
        let runner: any ProbeNativeDownloadRunning = runtime
        let projection = await runner.nativeTimingReport()
        #expect(projection.batchState == .completed)
        #expect(projection.batch.connectionCount == 14 && projection.batch.failedConnectionCount == 0)
        #expect(projection.batch.rates.endToEndBytesPerSecond == result.endToEndBytesPerSecond)
        #expect(projection.batch.rates.requestToSavedBytesPerSecond != nil)
        #expect(projection.batch.observation(for: .discovery) == .measured)
        #expect(projection.batch.observation(for: .authorizationWait) == .notOccurred)
        guard case .saved(let copy) = result.reports.first?.report.download else { Issue.record("no saved synthetic copy"); await runtime.disconnect(); return }
        #expect(try Data(contentsOf: copy.location).count == 73)
        #expect(copy.contentDigest == "7acf758fc9b0ff8b47eeec0e5ec80039cd3b14ec6217a755a9db5832d8bdab0d")
        await #expect(throws: ConnectionIssue.missingCredential) { try await vault.keys() }
        await runtime.disconnect()
    }
}
