#if os(macOS)
import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
@testable import KoeStore

// One synthetic card behind the real BluetoothCardAccess, DownloadQueue, registration
// policy and SQLite library. As on the real card, every physical connection
// authenticates again and then serves exactly one list request or one download.
private enum CardChange: String, CaseIterable, Sendable {
    case otherCard, otherFirmware, added, removed, renamed, resized
}
private struct CardTraffic: Equatable, Sendable {
    var connections = 0, counts = 0, windows = 0
    var downloads: [String] = []
}
private actor BatchRadio: BluetoothRadio {
    private static let prefix: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0]
    private let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
                                              manufacturerData: Data(BatchRadio.prefix + [2, 5]))
    private let original: [RecordingEntry]
    private let wire: Data
    private var entries: [RecordingEntry]
    private var serial = "SYNTHETIC-BT-01"
    private var version: [UInt8] = [2, 5]
    private var reachable = true
    private var onFirstDownload: (@Sendable (isolated BatchRadio) -> Void)?
    private var gate: PR46Gate?
    private var traffic = CardTraffic()
    private var open: Set<UUID> = []
    private var mostOpen = 0

    init(listed: Int, bytes: Data) throws {
        original = (1...listed).map {
            RecordingEntry(index: String($0), originalName: "synthetic-bt-\($0)", recordedTime: "20260101000000", byteCount: UInt64(bytes.count))
        }
        entries = original; wire = try pr46Wire(bytes)
    }
    // Runs while the first file is being sent, so the next check must notice it.
    func whenFirstFileIsRequested(_ action: @escaping @Sendable (isolated BatchRadio) -> Void) { onFirstDownload = action }
    func apply(_ change: CardChange) {
        let last = entries[entries.count - 1]
        func replaceLast(name: String, bytes: UInt64) {
            entries[entries.count - 1] = RecordingEntry(index: last.index, originalName: name, recordedTime: last.recordedTime, byteCount: bytes)
        }
        switch change {
        case .otherCard: serial = "SYNTHETIC-BT-02"
        case .otherFirmware: version = [2, 6]
        case .added: entries.append(RecordingEntry(index: "99", originalName: "synthetic-later", recordedTime: "20260102000000", byteCount: 99))
        case .removed: entries.removeLast()
        case .renamed: replaceLast(name: "synthetic-other", bytes: last.byteCount)
        case .resized: replaceLast(name: last.originalName, bytes: last.byteCount + 1)
        }
    }
    func restore() { entries = original; serial = "SYNTHETIC-BT-01"; version = [2, 5]; reachable = true }
    func loseCard() { reachable = false }
    func holdNextConnection(_ gate: PR46Gate) { self.gate = gate }
    func counted() -> CardTraffic { traffic }
    func openConnections() -> Int { open.count }
    func mostConnectionsAtOnce() -> Int { mostOpen }

    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        if let gate { self.gate = nil; await gate.hold(); try Task.checkCancellation() }
        guard id == card.id, reachable else { throw BluetoothFailure.disconnected }
        let information = Data([0x81] + Self.prefix + version + [3, 0, 0, 0])
        let identity = Data([0x82]) + Data(serial.utf8) + Data(repeating: 0, count: 15 - serial.utf8.count)
        let challenge = Data([0xc2, 1, 0]) + Data(0..<12) + Data([0])
        let completion = Data([0xc3, 1, 0, 1]) + Data(repeating: 0, count: 12)
        let replies = try [information, identity, challenge, completion].map {
            try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16))
        }
        traffic.connections += 1; open.insert(generation); mostOpen = max(mostOpen, open.count)
        return BatchPhysical(generation: generation, radio: self, replies: replies)
    }
    func closed(_ generation: UUID) { open.remove(generation) }
    func answer(_ command: UInt16, _ body: Data) throws -> [Data] {
        guard command == 0x43 else {
            traffic.counts += 1
            return [try Frame(command: 0x42, body: pr46U32(UInt32(entries.count)) + pr46U32(1) + pr46U32(0)).encoded()]
        }
        traffic.windows += 1
        let bytes = Array(body), first = Int(bytes[0]), last = Int(bytes[4]) // synthetic lists stay below 256
        let rows = (first...last).filter { $0 <= entries.count }.map { index -> String in
            let entry = entries[index - 1]
            return "\(index),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }
        return [try Frame(command: 0x43, body: Data(rows.joined().utf8)).encoded()]
    }
    func file(_ name: String) -> Data {
        traffic.downloads.append(name)
        if let action = onFirstDownload { onFirstDownload = nil; action(self) }
        return wire
    }
}
private actor BatchPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    private let radio: BatchRadio
    private var replies: [Data]
    private var used = false
    private let notice = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, radio: BatchRadio, replies: [Data]) { self.generation = generation; self.radio = radio; self.replies = replies }
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .sent }
    func readAuthentication() throws -> BluetoothPacket {
        guard !replies.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: replies.removeFirst())
    }
    private func use() throws { guard !used, replies.isEmpty else { throw BluetoothFailure.busy }; used = true }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        try use(); return try await radio.answer(command, body)
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        guard request.generation == generation else { throw BluetoothFailure.staleGeneration }
        try use()
        let bytes = await radio.file(request.originalName), pair = AsyncThrowingStream<BluetoothDownloadEvent, Error>.makeStream()
        pair.continuation.yield(.packet(generation: generation, attempt: request.attempt, bytes: bytes))
        pair.continuation.yield(.windowEnded(generation: generation, attempt: request.attempt))
        pair.continuation.finish()
        return BluetoothDownloadStart(outcome: .sent, events: pair.stream)
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func close() async { notice.continuation.finish(); await radio.closed(generation) }
}

private struct BluetoothBatch: Sendable {
    let fixture: PR46Fixture
    let radio: BatchRadio
    let access: BluetoothCardAccess
    let authorization: CardDownloadAuthorization
    let choices: [ListingSelection]
    let source: any DownloadSource

    static func make(listed: Int = 3, files: Int = 3) async throws -> Self {
        let fixture = try await PR46Fixture.make(count: 1) // supplies the real library and one strict Ogg page
        let radio = try BatchRadio(listed: listed, bytes: fixture.bytes), access = try BluetoothCardAccess(radio: radio)
        let card = try #require(try await access.discover().first)
        _ = try await access.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        let snapshot = try await access.refresh().snapshot
        var choices: [ListingSelection] = []
        for entry in snapshot.entries.prefix(files) { choices.append(try await access.listing.prepareSelection(entry)) }
        let authorization = try CardDownloadAuthorization(snapshot: snapshot, targets: choices.map(\.entry),
            outputDirectory: fixture.audio, confirmedTargets: true, confirmedOutput: true)
        let source = try await access.makeDownloadSource(authorization)
        return .init(fixture: fixture, radio: radio, access: access, authorization: authorization, choices: choices, source: source)
    }
    // The composition the App uses.
    func policy() async throws -> DownloadRegistrationPolicy {
        let review = try await access.makeDownloadReview(authorization)
        return DownloadRegistrationPolicy(library: fixture.library, selections: choices, sessions: review, lists: review)
    }
    func queue(_ policy: DownloadRegistrationPolicy) async throws -> (queue: DownloadQueue, ids: [UUID]) {
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy)
        var ids: [UUID] = []
        for value in choices {
            ids.append(try await queue.enqueue(DownloadRequest(session: value.session, entry: value.entry,
                                                              candidate: value.candidate, forceDownload: value.forceDownload)))
        }
        return (queue, ids)
    }
    // Only the first recording exists: on the card's request log, in SQLite and on disk.
    func expectOnlyTheFirstWasDownloaded(_ first: DownloadReport) async throws {
        guard case .saved(let copy) = first.download else { throw PR46SetupFailure.incompleteControl }
        #expect(first.attemptCopyFact == .savedRegistered)
        #expect(await radio.counted().downloads == ["synthetic-bt-1"])
        #expect(try await repairRows(fixture.library) == [1, 1, 1])
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        #expect(try await fixture.library.recordings().map(\.fileState) == [.present])
    }
    func cleanup(_ queue: DownloadQueue) async { await queue.shutdown(); await access.disconnect(); await fixture.cleanup() }
}

@Suite(.storeExecutor) struct BluetoothBatchTests {
    // One confirmation, no reconnect and no new choice by the user. Also measures what
    // the two full checks before each file cost in connections.
    @Test(arguments: [2, 6])
    func oneAuthorizationDownloadsAndRegistersEveryRecording(listed: Int) async throws {
        let batch = try await BluetoothBatch.make(listed: listed, files: 2)
        let (queue, ids) = try await batch.queue(batch.policy()), before = await batch.radio.counted()
        var streams: [AsyncThrowingStream<DownloadEvent, any Error>] = []
        for id in ids { streams.append(await queue.events(for: id)) }
        try await queue.start()
        for stream in streams {
            let report = try await pr46Report(stream)
            #expect(report.attemptCopyFact == .savedRegistered)
            guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
            #expect(try Data(contentsOf: copy.location) == batch.fixture.bytes)
        }
        // The session the user selected in is long gone; the batch did not need it.
        await #expect(throws: SessionFailure.unavailable) { try await batch.access.sessions.currentSession() }
        #expect(try await repairRows(batch.fixture.library) == [2, 2, 2])
        #expect(try repairFiles(batch.fixture.audio) == .init(partials: 0, formals: 2, inodes: 2))
        let after = await batch.radio.counted(), pages = (listed + 4) / 5
        #expect(after.downloads == ["synthetic-bt-1", "synthetic-bt-2"])
        #expect(after.counts - before.counts == 2 * 2 * (1 + pages)) // files x checks x counts per list
        #expect(after.windows - before.windows == 2 * 2 * pages)
        #expect(after.connections - before.connections == 2 * (2 * (1 + 2 * pages) + 1))
        #expect(await batch.radio.mostConnectionsAtOnce() == 1)
        print("TASK80_MEASURED listed=\(listed) files=2 connections=\(after.connections - before.connections) counts=\(after.counts - before.counts) windows=\(after.windows - before.windows)")
        await batch.cleanup(queue)
    }

    // The reported defect. It stays refused: a lost session is never an unchanged list.
    @Test func theFirstSessionCannotVouchForTheSecondRecording() async throws {
        let batch = try await BluetoothBatch.make(listed: 2, files: 2)
        let policy = DownloadRegistrationPolicy(library: batch.fixture.library, selections: batch.choices,
                                                sessions: batch.access.sessions, lists: batch.access.listing)
        let (queue, ids) = try await batch.queue(policy)
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first), refused = try await pr46Report(second)
        #expect(refused.download == .failed(.interrupted) && refused.attemptCopyFact == .noneFromThisAttempt)
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        await batch.cleanup(queue)
    }

    @Test(arguments: CardChange.allCases)
    private func aChangedCardStopsTheRestForGood(change: CardChange) async throws {
        let batch = try await BluetoothBatch.make()
        await batch.radio.whenFirstFileIsRequested { $0.apply(change) }
        let (queue, ids) = try await batch.queue(batch.policy())
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first), refused = try await pr46Report(second)
        #expect(refused.download == .failed(.interrupted) && refused.attemptCopyFact == .noneFromThisAttempt)
        // Nothing about the second file was recorded, not even the intent.
        #expect(try c4Count(batch.fixture.reference, "SELECT count(*) FROM download_registration_handoffs") == 1)
        // Putting the old card or list back does not revive this authorization.
        await batch.radio.restore()
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(ids[1]) }
        #expect(await queue.snapshot().items.map(\.state) == [.saved, .failed, .failed])
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        await batch.cleanup(queue)
    }

    enum Stop: String, CaseIterable, Sendable { case disconnected, cancelled }
    @Test(arguments: Stop.allCases)
    func stoppingWhileTheSecondIsCheckedRequestsNothingMore(stop: Stop) async throws {
        let batch = try await BluetoothBatch.make(), gate = PR46Gate()
        // Holds the first connection after the first file: the second file's list check.
        await batch.radio.whenFirstFileIsRequested { $0.holdNextConnection(gate) }
        let (queue, ids) = try await batch.queue(batch.policy())
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first)
        try await pr46Bounded { await gate.ready() }
        switch stop {
        case .disconnected:
            await batch.access.disconnect(); gate.open()
            #expect(try await pr46Report(second).download == .failed(.interrupted))
            await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(ids[1]) }
        case .cancelled:
            let cancelling = Task { await queue.cancelRemaining() }
            try await pr46Bounded {
                while await queue.snapshot().items[1].state != .cancelled { try Task.checkCancellation(); await Task.yield() }
            }
            gate.open(); await cancelling.value
            #expect(try await pr46Report(second).download == .cancelled)
            #expect(await queue.snapshot().items.map(\.state) == [.saved, .cancelled, .cancelled])
        }
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        await batch.cleanup(queue)
    }

    // A failed read proves nothing either way: the queue waits for the user, and an
    // explicit retry under the same authorization starts with a complete new check.
    @Test func anUnreachableCardPausesTheBatchAndARetryChecksAgain() async throws {
        let batch = try await BluetoothBatch.make()
        await batch.radio.whenFirstFileIsRequested { $0.loseCard() }
        let (queue, ids) = try await batch.queue(batch.policy())
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first)
        #expect(try await pr46Report(second).download == .failed(.interrupted))
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        // Refused by the check itself: an unread list did not pass as an unchanged one.
        #expect(try c4Count(batch.fixture.reference, "SELECT count(*) FROM download_registration_handoffs") == 1)
        await batch.radio.restore()
        let before = await batch.radio.counted(), third = await queue.events(for: ids[2])
        try await queue.retry(ids[1])
        #expect(try await pr46Report(third).attemptCopyFact == .savedRegistered)
        let after = await batch.radio.counted()
        #expect(after.downloads == ["synthetic-bt-1", "synthetic-bt-2", "synthetic-bt-3"])
        #expect(after.windows - before.windows == 4) // two files, two checks each
        #expect(try await repairRows(batch.fixture.library) == [3, 3, 3])
        await batch.cleanup(queue)
    }

    @Test func aReviewEndsWithItsAuthorization() async throws {
        let batch = try await BluetoothBatch.make(), review = try await batch.access.makeDownloadReview(batch.authorization)
        let selected = batch.authorization.snapshot
        #expect(try await review.currentSession() == selected.session)
        #expect(try await review.revalidate(selected).entries == selected.entries)
        // Only the confirmed list can be checked, and no other session is accepted.
        let other = SessionContext(generation: UUID(), identity: selected.session.identity, firmware: selected.session.firmware)
        await #expect(throws: SessionFailure.staleSession) { try await review.verify(other) }
        let foreign = ListSnapshot(session: other, independentCount: selected.independentCount, entries: selected.entries,
                                   coveredRanges: selected.coveredRanges, completeness: selected.completeness)
        await #expect(throws: ListingFailure.selectionChanged) { try await review.revalidate(foreign) }
        await batch.access.disconnect()
        let ended = await batch.radio.counted()
        await #expect(throws: SessionFailure.staleSession) { try await review.currentSession() }
        await #expect(throws: ListingFailure.sessionChanged) { try await review.revalidate(selected) }
        await #expect(throws: CardDownloadFailure.revoked) { _ = try await batch.access.makeDownloadReview(batch.authorization) }
        #expect(await batch.radio.counted() == ended) // refused without touching the card
        #expect(await batch.radio.openConnections() == 0)
        await batch.fixture.cleanup()
    }
}
#endif
