import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeSession
import KoeDownload
import KoeTestSupport

// Plain imports only: everything here is what the App can reach. The radio is
// synthetic, and no CoreBluetooth object, credential or recording is involved.
private let deviceText = String(repeating: "11", count: 16)
private let transportText = String(repeating: "22", count: 16)

private actor AccessLedger {
    private(set) var scans = 0
    private(set) var connections = 0
    private(set) var controls: [UInt16] = []
    private(set) var downloads: [BluetoothDownloadRequest] = []
    private(set) var open: Set<UUID> = []
    private(set) var hotspots: [HotspotLinkStub] = []
    func didScan() { scans += 1 }
    func didOpen(_ id: UUID) { connections += 1; open.insert(id) }
    func didClose(_ id: UUID) { open.remove(id) }
    func didRead(_ command: UInt16) { controls.append(command) }
    func didRequest(_ request: BluetoothDownloadRequest) { downloads.append(request) }
    func didReserve(_ link: HotspotLinkStub) { hotspots.append(link) }
}

private actor AccessPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    private let ledger: AccessLedger
    private let payload: [Data]
    private var replies: [Data]
    private var used = false
    private var hotspot: HotspotLinkStub?
    private let closing: CloseGate?
    private let notice = AsyncStream<BluetoothNotice>.makeStream()

    init(generation: UUID, ledger: AccessLedger, serial: String, payload: [Data], closing: CloseGate?) throws {
        self.generation = generation; self.ledger = ledger; self.payload = payload; self.closing = closing
        let information = Data([0x81, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5, 3, 0, 0, 0])
        let identity = Data([0x82]) + Data(serial.utf8) + Data(repeating: 0, count: 15 - serial.utf8.count)
        let challenge = Data([0xc2, 1, 0]) + Data(0..<12) + Data([0])
        let completion = Data([0xc3, 1, 0, 1]) + Data(repeating: 0, count: 12)
        let blocks: [Data] = [information, identity, challenge, completion]
        replies = try blocks.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .sent }
    func readAuthentication() throws -> BluetoothPacket {
        guard !replies.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: replies.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !used, replies.isEmpty else { throw BluetoothFailure.busy }
        used = true; await ledger.didRead(command)
        let bytes = command == 0x42 ? Data([1, 0, 0, 0, 1, 0, 0, 0, 7, 8, 9, 10]) : Data("1,sample,20260101000000,73;".utf8)
        return [try Frame(command: command, body: bytes).encoded()]
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        guard !used, replies.isEmpty, request.generation == generation else { throw BluetoothFailure.busy }
        used = true; await ledger.didRequest(request)
        let stream = AsyncThrowingStream<BluetoothDownloadEvent, Error>.makeStream()
        for bytes in payload { stream.continuation.yield(.packet(generation: generation, attempt: request.attempt, bytes: bytes)) }
        stream.continuation.yield(.windowEnded(generation: generation, attempt: request.attempt))
        stream.continuation.finish()
        return BluetoothDownloadStart(outcome: .sent, events: stream.stream)
    }
    func hotspotLink() async throws -> any HotspotLink {
        guard !used, replies.isEmpty else { throw BluetoothFailure.busy }
        used = true
        let link = HotspotLinkStub()
        hotspot = link; await ledger.didReserve(link)
        return link
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func close() async {
        if hotspot != nil { await closing?.pass() }
        notice.continuation.finish(); await hotspot?.disconnect(); await ledger.didClose(generation)
    }
}

// Bluetooth that does not let go of a hotspot's connection until the test says so, or after
// 10 s, so that a missing limit fails the test instead of holding up the run.
private actor CloseGate {
    private var isOpen = false
    func open() { isOpen = true }
    func pass() async {
        let end = ContinuousClock.now.advanced(by: .seconds(10))
        while !isOpen, ContinuousClock.now < end { try? await ContinuousClock().sleep(for: .milliseconds(5)) }
    }
}

private actor AccessRadio: BluetoothRadio {
    let ledger = AccessLedger()
    private let payload: [Data]
    private var serial = "SYNTHETIC-01"
    private let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5]))
    private let closing: CloseGate?
    init(payload: [Data] = [], closing: CloseGate? = nil) { self.payload = payload; self.closing = closing }
    func replaceCard() { serial = "SYNTHETIC-02" }
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async {
        await ledger.didScan(); report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        guard id == card.id else { throw BluetoothFailure.unavailable }
        let link = try AccessPhysical(generation: generation, ledger: ledger, serial: serial, payload: payload, closing: closing)
        await ledger.didOpen(generation)
        return link
    }
}

private func syntheticPayload() throws -> [Data] {
    var file = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
    for _ in 0..<6 { file.deleteLastPathComponent() }
    let contract = try ReceiveContract.load(from: file.appendingPathComponent("contracts/p0/v1/receive.json"))
    let vector = try #require(contract.downloads.first { $0.id == "normal" })
    return try vector.notifications.map { try SyntheticHex.decode($0) }
}
private func connected(_ radio: any BluetoothRadio) async throws -> (BluetoothCardAccess, ListSnapshot) {
    let access = try BluetoothCardAccess(radio: radio)
    let card = try #require(try await access.discover().first)
    _ = try await access.connect(card.id, device: deviceText, transport: transportText)
    return (access, try await access.refresh().snapshot)
}
private func authorization(_ snapshot: ListSnapshot, _ directory: URL) throws -> CardDownloadAuthorization {
    try CardDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries, outputDirectory: directory,
                                  confirmedTargets: true, confirmedOutput: true)
}

// The end of an earlier session is noticed in the background and may briefly answer busy.
private func whenIdle<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
    for _ in 0..<100_000 {
        do { return try await body() } catch ConnectionIssue.busy { await Task.yield() }
    }
    throw ConnectionIssue.busy
}

@Suite struct BluetoothCardAccessTests {
    @Test func creatingAccessTouchesNoRadioAndDownloadNeedsAConnection() async throws {
        let radio = AccessRadio(), access = try BluetoothCardAccess(radio: radio)
        #expect(await radio.ledger.scans == 0)
        #expect(await radio.ledger.connections == 0)
        await #expect(throws: ListingFailure.sessionChanged) { try await access.refresh() }
        #expect(await radio.ledger.connections == 0)
    }

    @Test func connectAndListUseOnlyReadCommands() async throws {
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        #expect(snapshot.completeness == .complete)
        #expect(snapshot.entries.map(\.originalName) == ["sample"])
        #expect(snapshot.session.identity == .verifiedSerial("SYNTHETIC-01"))
        #expect(try await access.sessions.currentSession() == snapshot.session)
        #expect(Set(await radio.ledger.controls) == [0x42, 0x43])
        #expect(await radio.ledger.downloads.isEmpty)
        #expect(await access.readFailure() == nil)
        await access.disconnect()
        #expect(await radio.ledger.open.isEmpty)
        await #expect(throws: ListingFailure.sessionChanged) { try await access.refresh() }
    }

    @Test func onlyTheAuthorizedRecordingIsRequestedAndItsGrantEndsWithTheConnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("koe-card-access-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let radio = AccessRadio(payload: try syntheticPayload()), (access, snapshot) = try await connected(radio)
        let source = try await access.makeDownloadSource(authorization(snapshot, directory))
        #expect(await radio.ledger.downloads.isEmpty)
        let entry = try #require(snapshot.entries.first), attempt = UUID()
        let request = DownloadRequest(session: snapshot.session, entry: entry, candidate: .none)
        guard case .unchanged = try await source.verify(request) else { Issue.record("selection changed"); return }
        let start = try await source.begin(request, attempt: attempt)
        #expect(start.outcome == .sent)
        var received = 0, ended = false
        for try await input in start.input {
            switch input {
            case .bytes(let id, let bytes): #expect(id == attempt); received += bytes.count
            case .windowEnded(let id): #expect(id == attempt); ended = true
            }
        }
        #expect(received >= 73 && ended)
        await source.end(attempt: attempt)
        #expect(await radio.ledger.downloads.map(\.originalName) == ["sample"])
        // The card can be listed again under the same grant.
        #expect(try await access.snapshot().entries.map(\.originalName) == ["sample"])
        await access.disconnect()
        #expect(await radio.ledger.open.isEmpty)
        await #expect(throws: CardDownloadFailure.revoked) { try await source.begin(request, attempt: UUID()) }
        #expect(await radio.ledger.downloads.count == 1)
    }

    @Test func anotherCardDuringTheGrantIsReportedAsAnIdentityChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("koe-card-access-\(UUID())")
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        let source = try await access.makeDownloadSource(authorization(snapshot, directory))
        await radio.replaceCard()
        await #expect(throws: CardDownloadFailure.identityChanged) { try await access.snapshot() }
        let request = DownloadRequest(session: snapshot.session, entry: try #require(snapshot.entries.first), candidate: .none)
        guard case .changed = try await source.verify(request) else { Issue.record("grant survived another card"); return }
        #expect(await radio.ledger.downloads.isEmpty)
        await access.disconnect()
    }

    @Test func invalidCredentialTextStopsBeforeConnecting() async throws {
        let radio = AccessRadio(), access = try BluetoothCardAccess(radio: radio)
        let card = try #require(try await access.discover().first)
        await #expect(throws: ConnectionIssue.invalidCredential) {
            try await access.connect(card.id, device: "synthetic", transport: transportText)
        }
        #expect(await radio.ledger.connections == 0)
        _ = try await access.connect(card.id, device: deviceText, transport: transportText)
        #expect(await radio.ledger.connections == 1)
        await access.disconnect()
    }

    @Test func oneGrantAtATimeAndNoDiscoveryWhileItIsActive() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("koe-card-access-\(UUID())")
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        let grant = try authorization(snapshot, directory)
        _ = try await access.makeDownloadSource(grant)
        await #expect(throws: CardDownloadFailure.busy) { _ = try await access.makeDownloadSource(grant) }
        await #expect(throws: ConnectionIssue.busy) { try await access.discover() }
        await access.disconnect()
        await #expect(throws: CardDownloadFailure.busy) { _ = try await access.makeDownloadSource(grant) }
    }

    // MARK: The hotspot

    @Test func theHotspotHoldsOneAuthorizedConnectionAndTheListCanBeReadAfterIt() async throws {
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        let grant = try authorization(snapshot, FileManager.default.temporaryDirectory)
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeHotspot(grant) } // nothing authorized yet
        _ = try await access.makeDownloadSource(grant)
        let before = await radio.ledger.connections
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        #expect(hotspot.session == snapshot.session)
        #expect(await radio.ledger.connections == before) // nothing is opened before the hotspot is
        #expect(try await access.snapshot().entries.count == 1) // so the list can still be checked
        try await hotspot.controller.open()
        #expect(await radio.ledger.hotspots.count == 1)
        #expect(await radio.ledger.open.count == 1)
        await #expect(throws: CardDownloadFailure.busy) { try await access.snapshot() }
        #expect(await hotspot.controller.close() == .closed)
        await hotspot.end()
        await hotspot.end()
        #expect(await radio.ledger.open.isEmpty)
        #expect(try await access.snapshot().entries.count == 1)
        #expect(await radio.ledger.downloads.isEmpty)
        await access.disconnect()
    }

    @Test func givingUpTheHotspotConnectionEndsWithinItsLimit() async throws {
        let gate = CloseGate(), radio = AccessRadio(closing: gate)
        // Much longer, so that only the limit of `end()` can count here.
        let (access, snapshot) = try await connected(LimitedClosingRadio(radio, limit: .seconds(60)))
        let grant = try authorization(snapshot, FileManager.default.temporaryDirectory)
        _ = try await access.makeDownloadSource(grant)
        let timing = HotspotTiming(open: .seconds(5), close: .seconds(5), end: .milliseconds(200))
        let hotspot = try await access.makeHotspot(grant, timing: timing)
        try await hotspot.controller.open()
        #expect(await hotspot.controller.close() == .closed)
        await hotspot.end()
        #expect(hotspot.isGone) // for koe, whatever Bluetooth does
        #expect(await radio.ledger.open.count == 1) // Bluetooth still holds it, so nothing else may connect
        await #expect(throws: CardDownloadFailure.busy) { try await access.snapshot() }
        await gate.open()
        try await downloadEventually { await radio.ledger.open.isEmpty }
        try await downloadEventually { (try? await access.snapshot())?.entries.count == 1 } // usable again
        await access.disconnect()
    }

    // The same card connected again is another session, and its hotspot another one.
    @Test func aHotspotEndsWithItsAuthorization() async throws {
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        let grant = try authorization(snapshot, FileManager.default.temporaryDirectory)
        _ = try await access.makeDownloadSource(grant)
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        await access.disconnect()
        let card = try #require(try await whenIdle { try await access.discover() }.first)
        _ = try await whenIdle { try await access.connect(card.id, device: deviceText, transport: transportText) }
        let before = await radio.ledger.connections
        await #expect(throws: HotspotFailure.connectionLost) { try await hotspot.controller.open() }
        #expect(await hotspot.controller.close() == .notOpened)
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeHotspot(grant) }
        #expect(await radio.ledger.connections == before)
        #expect(await radio.ledger.hotspots.isEmpty)
        await access.disconnect()
    }

    @Test func anotherCardGetsNoHotspotCommand() async throws {
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        let grant = try authorization(snapshot, FileManager.default.temporaryDirectory)
        _ = try await access.makeDownloadSource(grant)
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        await radio.replaceCard()
        await #expect(throws: HotspotFailure.connectionLost) { try await hotspot.controller.open() }
        #expect(await radio.ledger.hotspots.isEmpty)
        #expect(await radio.ledger.open.isEmpty)
        await #expect(throws: CardDownloadFailure.identityChanged) { _ = try await access.makeHotspot(grant) }
        await access.disconnect()
    }

    // Ending the batch closes the connection, and with it the only way to the hotspot.
    @Test func disconnectingWhileTheHotspotIsOpenIsNeverCalledClosed() async throws {
        let radio = AccessRadio(), (access, snapshot) = try await connected(radio)
        let grant = try authorization(snapshot, FileManager.default.temporaryDirectory)
        _ = try await access.makeDownloadSource(grant)
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        try await hotspot.controller.open()
        #expect(!hotspot.isGone)
        await access.disconnect()
        try await downloadEventually { hotspot.isGone }
        #expect(await radio.ledger.open.isEmpty)
        #expect(await hotspot.controller.close() == .unknown(.connectionLost))
    }
}
