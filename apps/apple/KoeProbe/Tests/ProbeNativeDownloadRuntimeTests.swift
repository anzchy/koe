import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
import KoeTestSupport
@testable import KoeProbeCore

private actor NativeRuntimeLedger {
    var opened: [UUID] = []
    var downloads: [BluetoothDownloadRequest] = []
    var controls: [UInt16] = []
    func open(_ id: UUID) { opened.append(id) }
    func command(_ value: UInt16) { controls.append(value) }
    func download(_ request: BluetoothDownloadRequest) { downloads.append(request) }
    func counts() -> (Int, Int, Int) { (opened.count, downloads.count, controls.count) }
}
private actor NativeRuntimePhysical: BluetoothConnection {
    nonisolated let generation: UUID
    let ledger: NativeRuntimeLedger
    var replies: [Data]
    var used = false
    var closed = false
    let notice = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, ledger: NativeRuntimeLedger) throws {
        self.generation = generation; self.ledger = ledger
        let layout = Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5])
        let serial = Data("SYNTHETIC-01".utf8)
        let information = Data([UInt8(0x81)]) + layout + Data([3,0,0,0])
        let identity = Data([UInt8(0x82)]) + serial + Data(repeating: 0, count: 15 - serial.count)
        let challenge = Data([UInt8(0xc2),1,0]) + Data((0..<12).map(UInt8.init)) + Data([0])
        let completion = Data([UInt8(0xc3),1,0,1]) + Data(repeating: 0, count: 12)
        let blocks: [Data] = [information, identity, challenge, completion]
        replies = try blocks.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) throws -> SendOutcome { guard !closed, bytes.count == 16 else { throw BluetoothFailure.invalidAuthentication }; return .sent }
    func readAuthentication() throws -> BluetoothPacket {
        guard !closed, !replies.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: replies.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !used, !closed, replies.isEmpty else { throw BluetoothFailure.busy }
        used = true; await ledger.command(command)
        let bytes = command == 0x42 ? Data([1,0,0,0,1,0,0,0,7,8,9,10]) : Data("1,sample,20260101000000,73;".utf8)
        return [try Frame(command: command, body: bytes).encoded()]
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        guard !used, !closed, replies.isEmpty, request.generation == generation else { throw BluetoothFailure.busy }
        used = true; await ledger.download(request)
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
private actor NativeRuntimeRadio: BluetoothRadio {
    let ledger = NativeRuntimeLedger()
    nonisolated let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a, manufacturerData: Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5]))
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        guard id == card.id else { throw BluetoothFailure.unavailable }
        await ledger.open(generation)
        return try NativeRuntimePhysical(generation: generation, ledger: ledger)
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
        #expect(timings.filter { $0.phase == .connection }.count == 10)
        #expect(timings.filter { $0.phase == .authentication }.count == 10)
        #expect(timings.filter { $0.phase == .connection }.allSatisfy { $0.succeeded == true })
        guard case .saved(let copy) = result.reports.first?.report.download else { Issue.record("no saved synthetic copy"); await runtime.disconnect(); return }
        #expect(try Data(contentsOf: copy.location).count == 73)
        #expect(copy.contentDigest == "7acf758fc9b0ff8b47eeec0e5ec80039cd3b14ec6217a755a9db5832d8bdab0d")
        await #expect(throws: ConnectionIssue.missingCredential) { try await vault.keys() }
        await runtime.disconnect()
    }
}
