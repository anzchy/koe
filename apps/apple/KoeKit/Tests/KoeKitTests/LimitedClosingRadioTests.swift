import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeTestSupport
@_spi(CardAccess) import KoeSession
@_spi(CardAccess) import KoeDownload

/// Bluetooth that stops closing connections while this is shut. It opens by itself after
/// 15 s, so a missing limit fails the test and nothing is left waiting for ever.
///
/// It is also the clock of the limit: that is over at once for a closing that is stuck, and
/// never for any other, however slow the computer is.
private actor Shutter {
    private(set) var isShut = false
    private(set) var waiting = 0
    func shut() { isShut = true }
    func open() { isShut = false }
    func pass() async {
        waiting += 1; defer { waiting -= 1 }
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        while isShut, ContinuousClock.now < end { try? await ContinuousClock().sleep(for: .milliseconds(5)) }
        isShut = false
    }
    func wait(_ duration: Duration) async throws { if !isShut { try await ContinuousClock().sleep(for: .seconds(600)) } }
}
private actor StuckPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    private let radio: StuckRadio
    private let shutter: Shutter
    private var replies: [Data]
    private let notice = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, radio: StuckRadio, shutter: Shutter) throws {
        self.generation = generation; self.radio = radio; self.shutter = shutter
        let blocks: [Data] = [
            Data([0x81, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5, 3, 0, 0, 0]),
            Data([0x82]) + Data("SYNTHETIC-LC-01".utf8).prefix(15),
            Data([0xc2, 1, 0]) + Data(0..<12) + Data([0]),
            Data([0xc3, 1, 0, 1]) + Data(repeating: 0, count: 12)
        ]
        replies = try blocks.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .sent }
    func readAuthentication() throws -> BluetoothPacket {
        guard !replies.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: replies.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try await radio.answer(on: generation)
        let bytes = command == 0x42 ? Data([1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]) : Data("1,sample,20260101000000,73;".utf8)
        return [try Frame(command: command, body: bytes).encoded()]
    }
    func hotspotLink() async -> any HotspotLink {
        await radio.pass(.reserving)
        return HotspotLinkStub()
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func close() async {
        await shutter.pass()
        notice.continuation.finish(); await radio.closed(generation)
    }
}
/// What Bluetooth is asked before it can be closed.
enum OpeningStep: CaseIterable, Sendable { case availability, reserving }

private actor StuckRadio: BluetoothRadio {
    private(set) var scans = 0
    private(set) var connections = 0
    private(set) var open: Set<UUID> = []
    private(set) var closings = 0
    private var holdsAnswers = false
    private var held: (connection: UUID, answer: CheckedContinuation<Void, any Error>)?
    var isHolding: Bool { held != nil }
    private let shutter: Shutter
    private let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5]))
    init(_ shutter: Shutter) { self.shutter = shutter }
    /// The next request gets no answer until its connection is closed.
    func holdAnswer() { holdsAnswers = true }
    func answer(on connection: UUID) async throws {
        guard holdsAnswers else { return }
        holdsAnswers = false
        try await withCheckedThrowingContinuation { held = (connection: connection, answer: $0) }
    }
    func closed(_ id: UUID) {
        closings += 1; open.remove(id)
        if held?.connection == id { held?.answer.resume(throwing: BluetoothFailure.disconnected); held = nil }
    }
    /// This step gets no answer until `letGo`, or for 15 s.
    private var stuckStep: OpeningStep?
    private(set) var isStuck = false
    func hold(_ step: OpeningStep) { stuckStep = step }
    func letGo() { stuckStep = nil }
    func pass(_ step: OpeningStep) async {
        guard stuckStep == step else { return }
        isStuck = true; defer { isStuck = false }
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        while stuckStep == step, ContinuousClock.now < end { try? await ContinuousClock().sleep(for: .milliseconds(5)) }
    }
    func availability() async -> BluetoothAvailability { await pass(.availability); return .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        scans += 1; report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection {
        connections += 1; open.insert(generation)
        return try StuckPhysical(generation: generation, radio: self, shutter: shutter)
    }
}

private let deviceText = String(repeating: "11", count: 16)
private let transportText = String(repeating: "22", count: 16)

@Suite(.timeLimit(.minutes(1))) struct LimitedClosingRadioTests {
    private let shutter: Shutter
    private let base: StuckRadio
    private let radio: LimitedClosingRadio
    init() {
        let shutter = Shutter()
        self.shutter = shutter; base = StuckRadio(shutter)
        radio = LimitedClosingRadio(base, wait: { try await shutter.wait($0) })
    }

    private func connect(_ access: BluetoothCardAccess) async throws -> ListSnapshot {
        let card = try #require(try await access.discover().first)
        _ = try await access.connect(card.id, device: deviceText, transport: transportText)
        return try await access.refresh().snapshot
    }
    private func authorize(_ access: BluetoothCardAccess) async throws -> CardDownloadAuthorization { try await source(access).grant }
    private func source(_ access: BluetoothCardAccess) async throws -> (grant: CardDownloadAuthorization, source: any DownloadSource) {
        let snapshot = try await connect(access)
        let grant = try CardDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries,
            outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
        return (grant, try await access.makeDownloadSource(grant))
    }
    /// Nothing reaches the card before it is free, also not through a new access. Then it
    /// can be used again without further steps.
    private func expectBusyUntilClosed(_ earlier: BluetoothCardAccess) async throws {
        let scans = await base.scans, connections = await base.connections, other = try BluetoothCardAccess(radio: radio)
        for access in [earlier, other] { await #expect(throws: ConnectionIssue.busy) { try await access.discover() } }
        await #expect(throws: BluetoothFailure.busy) { _ = try await radio.connect(id: UUID(), generation: UUID()) }
        await #expect(throws: BluetoothFailure.busy) { try await radio.scan(generation: UUID()) { _ in } }
        #expect(await base.scans == scans)
        #expect(await base.connections == connections)
        #expect(await base.open.count == 1)
        #expect(await shutter.isShut) // nothing has waited for Bluetooth until now
        await shutter.open()
        try await downloadEventually { !radio.isStuck }
        #expect(await base.open.isEmpty)
        #expect(try await connect(other).entries.count == 1)
        await other.disconnect()
    }

    @Test func connectionThatNeverClosesDoesNotHoldUpTheDisconnect() async throws {
        let access = try BluetoothCardAccess(radio: radio), waiting = try BluetoothCardAccess(radio: radio)
        let card = try #require(try await waiting.discover().first) // it has its card already
        _ = try await connect(access)
        await shutter.shut()
        await access.disconnect()
        await #expect(throws: ConnectionIssue.busy) { try await waiting.connect(card.id, device: deviceText, transport: transportText) }
        try await expectBusyUntilClosed(access)
    }

    // The limit of `end()` is over first. The disconnect then meets the same connection again.
    @Test func hotspotConnectionThatNeverClosesDoesNotHoldUpTheDisconnect() async throws {
        let access = try BluetoothCardAccess(radio: radio), grant = try await authorize(access)
        let hotspot = try await access.makeHotspot(grant, timing: HotspotTiming(open: .seconds(5), close: .seconds(5), end: .milliseconds(1)))
        try await hotspot.controller.open()
        #expect(await hotspot.controller.close() == .closed)
        await shutter.shut()
        await hotspot.end()
        await #expect(throws: CardDownloadFailure.busy) { try await access.snapshot() }
        await access.disconnect()
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeHotspot(grant) }
        try await expectBusyUntilClosed(access)
    }

    // The batch goes on after its card is free: its authorization has not ended.
    @Test func listCanBeReadAgainOnceTheConnectionIsClosed() async throws {
        let access = try BluetoothCardAccess(radio: radio), (grant, source) = try await source(access)
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        try await hotspot.controller.open()
        await shutter.shut()
        await hotspot.end()
        let connections = await base.connections
        #expect(radio.isStuck)
        await #expect(throws: CardDownloadFailure.busy) { try await access.snapshot() }
        let request = DownloadRequest(session: grant.snapshot.session, entry: try #require(grant.targets.first), candidate: .none)
        await #expect(throws: CardDownloadFailure.busy) { _ = try await source.begin(request, attempt: UUID()) }
        #expect(await base.connections == connections)
        await shutter.open()
        try await downloadEventually { !radio.isStuck }
        #expect(try await access.snapshot().entries.count == 1)
        await access.disconnect()
    }

    // Closing would end the request. If it is stuck, the request must not wait either.
    @Test func requestWithoutAnAnswerEndsWithTheStuckConnection() async throws {
        let access = try BluetoothCardAccess(radio: radio)
        _ = try await authorize(access)
        await base.holdAnswer()
        let reading = Task { try await access.snapshot() }
        try await downloadEventually { await base.isHolding }
        await shutter.shut()
        await access.disconnect()
        await #expect(throws: (any Error).self) { try await reading.value }
        try await expectBusyUntilClosed(access)
    }

    // Ended before there is a connection that could be closed, or while it is being prepared.
    @Test(arguments: OpeningStep.allCases) func openingWithoutAnAnswerDoesNotHoldUpTheEnd(step: OpeningStep) async throws {
        let access = try BluetoothCardAccess(radio: radio), grant = try await authorize(access)
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        await base.hold(step)
        let opening = Task { try await hotspot.controller.open() }
        try await downloadEventually { await base.isStuck }
        #expect(await hotspot.controller.close() == .notOpened)
        await hotspot.end()
        await access.disconnect()
        #expect(await base.isStuck) // still no answer
        await #expect(throws: (any Error).self) { try await opening.value }
        await base.letGo()
        try await downloadEventually { await base.open.isEmpty }
        #expect(try await connect(BluetoothCardAccess(radio: radio)).entries.count == 1)
    }

    // The disconnect waits for a limit that is not over yet. What it drops is gone already.
    @Test func keysAreDroppedBeforeBluetoothIsWaitedFor() async throws {
        let credentials = CardCredentials(), steady = LimitedClosingRadio(base, limit: .seconds(60))
        let access = try BluetoothCardAccess(radio: steady, credentials: credentials), grant = try await authorize(access)
        _ = try await credentials.keys()
        let hotspot = try await access.makeHotspot(grant, timing: steadyHotspot)
        try await hotspot.controller.open()
        await shutter.shut()
        let ending = Task { await access.disconnect() }
        try await downloadEventually { await shutter.waiting == 1 }
        await #expect(throws: (any Error).self) { _ = try await credentials.keys() }
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeHotspot(grant) }
        #expect(await shutter.isShut)
        #expect(!steady.isStuck) // a closing within its limit is waited for, as before
        await shutter.open()
        await ending.value
        #expect(await base.open.isEmpty)
    }

    @Test func connectionIsClosedOnceForEveryoneWhoAsks() async throws {
        let connection = try await radio.connect(id: UUID(), generation: UUID())
        await connection.close()
        await connection.close()
        #expect(await base.closings == 1)
        #expect(!radio.isStuck)
    }
}
