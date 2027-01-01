import Foundation
import Testing
import KoeProtocol
import KoeTransport
@_spi(CardAccess) import KoeSession
@testable import KoeProbeCore

private actor Ledger {
    var epochs: [UUID] = []
    var controls: [(UUID, UInt16)] = []
    func opened(_ id: UUID) { epochs.append(id) }
    func sent(_ id: UUID, _ command: UInt16) { controls.append((id, command)) }
    func counts() -> (Int, Int, Int) { (epochs.count, controls.count, Set(controls.map(\.0)).count) }
}
private actor SyntheticPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    let ledger: Ledger
    let total: Int
    let lateError: Bool
    let stalePacket: Bool
    var responses: [Data]
    let events = AsyncStream<BluetoothNotice>.makeStream()
    var closed = false
    init(generation: UUID, ledger: Ledger, total: Int, lateError: Bool, serial: String = "SYNTHETIC-01", stalePacket: Bool = false) throws {
        self.generation = generation; self.ledger = ledger; self.total = total; self.lateError = lateError; self.stalePacket = stalePacket
        let payload = Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5])
        let text = Data(serial.utf8)
        let information = Data([0x81]) + payload + Data([3,0,0,0])
        let serial = Data([0x82]) + text + Data(repeating: 0, count: 15 - text.count)
        let challenge = Data([0xc2,1,0]) + Data(0..<12) + Data([0])
        let completion = Data([0xc3,1,0,1]) + Data(repeating: 0, count: 12)
        let logical: [Data] = [information,
                       serial, challenge, completion]
        responses = try logical.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) throws -> SendOutcome {
        guard !closed, bytes.count == 16 else { throw BluetoothFailure.invalidAuthentication }; return .sent
    }
    func readAuthentication() throws -> BluetoothPacket {
        guard !closed, !responses.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: stalePacket ? UUID() : generation, bytes: responses.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !closed else { throw BluetoothFailure.disconnected }
        await ledger.sent(generation, command)
        if command == 0x42 {
            let bytes = (0..<4).map { UInt8(truncatingIfNeeded: UInt32(total) >> ($0 * 8)) }
            return [try Frame(command: 0x42, body: Data(bytes + [1,0,0,0,7,8,9,10])).encoded()]
        }
        let b = Array(body)
        func word(_ start: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[start + $1]) << ($1 * 8) } }
        let text = (word(0)...word(4)).map { "\($0),synthetic-\($0),20260101000000,73;" }.joined()
        var packets = [try Frame(command: 0x43, body: Data(text.utf8)).encoded()]
        if lateError { packets.append(try Frame(command: 0x0543).encoded()) }
        return packets
    }
    func notices() -> AsyncStream<BluetoothNotice> { events.stream }
    func close() { closed = true; events.continuation.yield(.disconnected); events.continuation.finish() }
    func loseLink() { events.continuation.yield(.disconnected) }
}
private actor SyntheticRadio: BluetoothRadio {
    let ledger = Ledger()
    let total: Int
    let denied: Bool
    let lateError: Bool
    let reauthenticationFault: Int
    var opened: [SyntheticPhysical] = []
    var scans = 0
    nonisolated let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
                                                 manufacturerData: Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5]))
    init(total: Int = 8, denied: Bool = false, lateError: Bool = false, reauthenticationFault: Int = 0) { self.total = total; self.denied = denied; self.lateError = lateError; self.reauthenticationFault = reauthenticationFault }
    func availability() -> BluetoothAvailability { denied ? .denied : .available }
    func waitForAuthorization() -> BluetoothAvailability { denied ? .denied : .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        scans += 1; report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        guard id == card.id else { throw BluetoothFailure.unavailable }
        let fault = opened.isEmpty ? 0 : reauthenticationFault
        let link = try SyntheticPhysical(generation: generation, ledger: ledger, total: total, lateError: lateError,
                                         serial: fault == 1 ? "SYNTHETIC-02" : "SYNTHETIC-01", stalePacket: fault == 2)
        opened.append(link); await ledger.opened(generation); return link
    }
    func scanCount() -> Int { scans }
    func last() -> SyntheticPhysical? { opened.last }
}
private func configured(_ radio: SyntheticRadio) async throws -> (SessionCoordinator, RecordingListing, ProbeConnectionAdapter) {
    let credentials = ProbeCredentials()
    try await credentials.install(device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
    let adapter = ProbeConnectionAdapter(radio: radio, credentials: credentials)
    let sessions = try SessionCoordinator(adapter: adapter)
    _ = try await sessions.discover()
    _ = try await sessions.connect(keys: credentials.keys())
    let listing = RecordingListing(sessions: sessions, adapter: ProbeListingAdapter(sessions: sessions, connections: adapter))
    return (sessions, listing, adapter)
}
private func eventually(_ condition: @escaping @Sendable () async -> Bool) async throws {
    for _ in 0..<10000 { if await condition() { return }; await Task.yield() }
    throw BluetoothFailure.incompleteWindow
}

@Suite struct ProbeAdapterTests {
    @Test func preCancelledReadEntriesNeverTouchThePhysicalConnection() async throws {
        let radio = SyntheticRadio(), (sessions, _, adapter) = try await configured(radio)
        let session = try await sessions.currentSession(), link = try await adapter.link(for: session)
        let physical = try #require(await radio.last())
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await link.read(session: session, command: 0x42, body: Data())
        }
        await #expect(throws: CancellationError.self) { try await read.value }
        let auth = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await link.readAuthentication()
        }
        await #expect(throws: CancellationError.self) { try await auth.value }
        #expect(await radio.ledger.counts().1 == 0)
        #expect(await physical.closed == false)
        await sessions.disconnect()
    }

    @Test func failedRuntimeConnectClearsInstalledCredentials() async throws {
        let vault = ProbeCredentials(), runtime = try ProbeRuntime(radio: SyntheticRadio(), credentials: vault)
        _ = try await runtime.discover()
        await #expect(throws: ConnectionIssue.invalidSelection) {
            try await runtime.connect(UUID(), device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        }
        await #expect(throws: ConnectionIssue.missingCredential) { try await vault.keys() }
    }
    @Test func failedOrDisconnectedSessionClearsRuntimeCredentials() async throws {
        for interrupted in [true, false] {
            let radio = SyntheticRadio(), vault = ProbeCredentials()
            let runtime = try ProbeRuntime(radio: radio, credentials: vault)
            let cards = try await runtime.discover(), card = try #require(cards.first)
            try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
            _ = try await vault.keys()
            if interrupted {
                let physical = try #require(await radio.last())
                await physical.loseLink()
                try await eventually { await runtime.sessions.status() == .failed(.interrupted) }
            } else { await runtime.sessions.disconnect() }
            for _ in 0..<10000 {
                do { _ = try await vault.keys() } catch { break }
                await Task.yield()
            }
            await #expect(throws: ConnectionIssue.missingCredential) { try await vault.keys() }
            await runtime.disconnect()
        }
    }

    @Test(arguments: [1, 2])
    func freshAuthenticationMustMatchSNAndPhysicalPacketEpochBeforeAnyRead(fault: Int) async throws {
        let radio = SyntheticRadio(reauthenticationFault: fault), (sessions, listing, _) = try await configured(radio)
        let result = try await listing.refresh()
        #expect(!result.isDownloadReady)
        #expect(result.failure != nil)
        #expect(await radio.ledger.counts().1 == 0)
        await sessions.disconnect()
    }

    @Test func permissionDeniedNeverScansAndIsNotNoDevice() async throws {
        let radio = SyntheticRadio(denied: true), vault = ProbeCredentials()
        let sessions = try SessionCoordinator(adapter: ProbeConnectionAdapter(radio: radio, credentials: vault))
        await #expect(throws: ConnectionIssue.permissionDenied) { try await sessions.discover() }
        #expect(await radio.scanCount() == 0)
        #expect(await sessions.status() == .failed(.permissionDenied))
    }
    @Test func completeEightUsesFreshAuthenticatedEpochForEveryRequestAndUnknownTrailerIsNotIdleProof() async throws {
        let radio = SyntheticRadio(), (sessions, listing, _) = try await configured(radio)
        let result = try await listing.refresh()
        #expect(result.isDownloadReady)
        #expect(result.snapshot.independentCount == 8)
        #expect(result.snapshot.entries.count == 8)
        #expect(result.snapshot.coveredRanges == [1...5, 6...8])
        let counts = await radio.ledger.counts()
        #expect(counts.0 == counts.1 + 1)
        #expect(counts.1 == 5) // initial count, two list windows, two count checks
        #expect(counts.1 == counts.2) // no two control windows share a physical epoch
        await sessions.disconnect()
    }
    @Test func lateErrorCannotTurnIntoACompleteList() async throws {
        let radio = SyntheticRadio(lateError: true), (sessions, listing, _) = try await configured(radio)
        let result = try await listing.refresh()
        #expect(!result.isDownloadReady)
        #expect(result.failure != nil)
        await sessions.disconnect()
    }
    @Test func disconnectInvalidatesLeaseAndExplicitReconnectMakesANewGeneration() async throws {
        let radio = SyntheticRadio(), (sessions, _, _) = try await configured(radio)
        let old = try await sessions.currentSession(), physical = try #require(await radio.last())
        await physical.loseLink()
        try await eventually { await sessions.status() == .failed(.interrupted) }
        await #expect(throws: SessionFailure.unavailable) { try await sessions.verify(old) }
        _ = try await sessions.discover()
        let new = try await sessions.connect(keys: SessionKeyMaterial(device: Data(repeating: 0x11, count: 16), transport: Data(repeating: 0x22, count: 16)))
        #expect(new.generation != old.generation)
        #expect(new.identity == old.identity)
        await sessions.disconnect()
    }
    @Test func narrowProbeLinkRejectsUnwindowedCommandsBeforeAnyControlWrite() async throws {
        let radio = SyntheticRadio(), (sessions, _, adapter) = try await configured(radio)
        let session = try await sessions.currentSession(), link = try await adapter.link(for: session)
        await #expect(throws: TransportFailure.forbiddenCommand) { try await link.writeControl(Data([1,2,3]), request: UUID()) }
        for command: UInt16 in [0x40,0x44,0x45,0x46] {
            await #expect(throws: TransportFailure.forbiddenCommand) { try await link.read(session: session, command: command, body: Data()) }
        }
        #expect(await radio.ledger.counts().1 == 0)
        await sessions.disconnect()
    }
}
