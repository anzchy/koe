import Foundation
import Testing
import KoeProtocol
import KoeTransport
@testable @_spi(CardAccess) import KoeSession
@testable @_spi(CardAccess) import KoeDownload

// Ordering between overlapping calls, which the App-level tests cannot pause. The
// radio is synthetic and serves one recording; no download is ever requested.
private actor ControlPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    private var replies: [Data]
    private let notice = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID) throws {
        self.generation = generation
        let blocks: [Data] = [
            Data([0x81, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5, 3, 0, 0, 0]),
            Data([0x82]) + Data("SYNTHETIC-CT-01".utf8).prefix(15),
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
    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        let bytes = command == 0x42 ? Data([1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]) : Data("1,sample,20260101000000,73;".utf8)
        return [try Frame(command: command, body: bytes).encoded()]
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func close() { notice.continuation.finish() }
}
private actor ControlRadio: BluetoothRadio {
    private(set) var connections = 0
    private let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5]))
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection {
        connections += 1; return try ControlPhysical(generation: generation)
    }
}
// Disconnects at the moment `connect` reports that it was accepted.
private struct DisconnectingObserver: CardAccessObserver {
    let access: BluetoothCardAccess
    func accepted() async { await access.disconnect() }
    func now() async -> Duration { .zero }
    func record(_ stage: CardAccessStage, attempt: UUID?, began: Duration, ended: Duration, succeeded: Bool?, occurred: Bool) async throws {}
    func submitted(attempt: UUID, at moment: ContinuousClock.Instant) async {}
}
// The end of an earlier session is noticed in the background and may briefly answer busy.
private func whenIdle<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
    for _ in 0..<100_000 {
        do { return try await body() } catch ConnectionIssue.busy { await Task.yield() }
    }
    throw ConnectionIssue.busy
}
private func connectTheCard(_ access: BluetoothCardAccess) async throws {
    let card = try #require(try await whenIdle { try await access.discover() }.first)
    _ = try await whenIdle {
        try await access.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
    }
}
private func authorizeAll(_ access: BluetoothCardAccess) async throws -> CardDownloadAuthorization {
    let snapshot = try await access.refresh().snapshot
    return try CardDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries,
        outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
}
private func controlled() async throws -> (radio: ControlRadio, access: BluetoothCardAccess, authorization: CardDownloadAuthorization) {
    let radio = ControlRadio(), access = try BluetoothCardAccess(radio: radio)
    try await connectTheCard(access)
    return (radio, access, try await authorizeAll(access))
}

@Suite struct BluetoothCardAccessControlTests {
    @Test func aDisconnectDuringTheAuthorizationCheckLeavesNoAuthorization() async throws {
        let (radio, access, authorization) = try await controlled(), before = await radio.connections
        // The check has passed and is suspended; the disconnect then runs to its end.
        await access.setAuthorizationCheckedForTesting { [weak access] in await access?.disconnect() }
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeDownloadSource(authorization) }
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeDownloadReview(authorization) }
        #expect(await radio.connections == before)
        #expect(try await access.discover().count == 1) // nothing still holds the card
    }

    // Same card, same advertisement, new connection: the card alone cannot tell them apart.
    @Test func aReconnectDuringTheAuthorizationCheckRefusesTheEarlierAuthorization() async throws {
        let (_, access, earlier) = try await controlled()
        await access.setAuthorizationCheckedForTesting { [weak access] in
            guard let access else { return }
            await access.setAuthorizationCheckedForTesting {} // only once
            await access.disconnect()
            do { try await connectTheCard(access) } catch { Issue.record(error) }
        }
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeDownloadSource(earlier) }
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeDownloadReview(earlier) }
        // The new connection is untouched and takes its own authorization.
        let current = try await authorizeAll(access)
        #expect(current.snapshot.session.generation != earlier.snapshot.session.generation)
        _ = try await access.makeDownloadSource(current)
        let review = try await access.makeDownloadReview(current)
        #expect(try await review.revalidate(current.snapshot).entries.count == 1)
        await access.disconnect()
    }

    @Test func aDisconnectDuringTheLastConnectionCheckEndsTheAttempt() async throws {
        let radio = ControlRadio(), access = try BluetoothCardAccess(radio: radio)
        let card = try #require(try await access.discover().first)
        await access.setConnectionCheckedForTesting { [weak access] in
            await access?.setConnectionCheckedForTesting {} // only once
            await access?.disconnect()
        }
        await #expect(throws: ConnectionIssue.cancelled) {
            _ = try await access.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        }
        #expect(await radio.connections == 1)
        try await connectTheCard(access) // an ended attempt leaves nothing behind
        #expect(try await access.refresh().isDownloadReady)
        await access.disconnect()
    }

    @Test func finishingAnotherAuthorizationKeepsTheCurrentOne() async throws {
        let (_, access, authorization) = try await controlled()
        _ = try await access.makeDownloadSource(authorization)
        await access.finishDownloads(for: UUID())
        #expect(try await access.snapshot().entries.count == 1) // authorization and keys still work
        _ = try await access.makeDownloadReview(authorization)
        await access.finishDownloads(for: authorization.id)
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await access.makeDownloadReview(authorization) }
        #expect(try await access.discover().count == 1)
    }

    @Test func aDisconnectBeforeTheKeysAreInstalledEndsTheConnectionAttempt() async throws {
        let radio = ControlRadio(), access = try BluetoothCardAccess(radio: radio)
        let card = try #require(try await access.discover().first)
        // Unusable key text shows whether the keys were reached at all.
        await #expect(throws: ConnectionIssue.cancelled) {
            _ = try await access.connect(card.id, device: "synthetic", transport: "synthetic", observer: DisconnectingObserver(access: access))
        }
        #expect(await radio.connections == 0)
    }
}
