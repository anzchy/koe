#if os(macOS)
import Foundation
import Testing
import GRDB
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
    var order: [String] = [] // every request as the card received it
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
    private var beforeAnswer: (count: Int, action: @Sendable (isolated BatchRadio) -> Void)?
    private var contradictory = false
    private var answerGate: PR46Gate?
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
    // Runs just before the card answers its nth count request from now on. One check of
    // up to five recordings reads the count twice, around its single page.
    func beforeCount(_ number: Int, _ action: @escaping @Sendable (isolated BatchRadio) -> Void) {
        beforeAnswer = (traffic.counts + number, action)
    }
    func contradictNextCount() { contradictory = true }
    // The next count is already decided when it is held, as if it were on its way.
    func holdNextCount(_ gate: PR46Gate) { answerGate = gate }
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
    func answer(_ command: UInt16, _ body: Data) async throws -> [Data] {
        let reply = try response(command, body)
        if command == 0x42, let gate = answerGate { answerGate = nil; await gate.hold() }
        return reply
    }
    private func response(_ command: UInt16, _ body: Data) throws -> [Data] {
        guard command == 0x43 else {
            traffic.counts += 1; traffic.order.append("count")
            if let next = beforeAnswer, next.count == traffic.counts { beforeAnswer = nil; next.action(self) }
            var counts = [entries.count]
            if contradictory { contradictory = false; counts.append(entries.count + 1) }
            return try counts.map { try Frame(command: 0x42, body: pr46U32(UInt32($0)) + pr46U32(1) + pr46U32(0)).encoded() }
        }
        traffic.windows += 1; traffic.order.append("window")
        let bytes = Array(body), first = Int(bytes[0]), last = Int(bytes[4]) // synthetic lists stay below 256
        let rows = (first...last).filter { $0 <= entries.count }.map { index -> String in
            let entry = entries[index - 1]
            return "\(index),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }
        return [try Frame(command: 0x43, body: Data(rows.joined().utf8)).encoded()]
    }
    func file(_ name: String) -> Data {
        traffic.downloads.append(name); traffic.order.append(name)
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

// A change that becomes visible while the second file is being checked. That file is
// checked once, directly before its request: count 1 opens the check, count 2 ends it.
private enum ChangeDuringCheck: String, CaseIterable, Sendable {
    case addedBetweenCounts, addedThenLost, contradictoryCounts, renamedBeforeRequest, addedBeforeRequest
    func schedule(on radio: isolated BatchRadio) {
        switch self {
        case .addedBetweenCounts: radio.beforeCount(2) { $0.apply(.added) }
        case .addedThenLost: radio.beforeCount(1) { $0.apply(.added); $0.loseCard() }
        case .contradictoryCounts: radio.beforeCount(2) { $0.contradictNextCount() }
        case .renamedBeforeRequest: radio.beforeCount(1) { $0.apply(.renamed) }
        case .addedBeforeRequest: radio.beforeCount(1) { $0.apply(.added) }
        }
    }
}
private enum Resume: String, CaseIterable, Sendable { case retry, skip }

// The end of an earlier session is noticed in the background and may briefly answer busy.
private func batchWhenIdle<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await pr46Bounded {
        while true {
            do { return try await body() } catch ConnectionIssue.busy { try Task.checkCancellation(); await Task.yield() }
        }
    }
}

// What each recording had cost the card when its `begin` was called and when it returned.
private actor BeginWitness: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    let radio: BatchRadio
    private let afterBegin: @Sendable (String) async throws -> Void
    private var spans: [(before: CardTraffic, after: CardTraffic)] = []
    init(_ base: DownloadRegistrationPolicy, radio: BatchRadio, afterBegin: @escaping @Sendable (String) async throws -> Void = { _ in }) {
        self.base = base; self.radio = radio; self.afterBegin = afterBegin
    }
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        let before = await radio.counted()
        let result: Result<ManagedDownloadPermit, any Error>
        do { result = .success(try await base.begin(c)) } catch { result = .failure(error) }
        let after = await radio.counted()
        spans.append((before: before, after: after))
        let permit = try result.get()
        try await afterBegin(c.request.entry.originalName)
        return permit
    }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: permit) }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: permit, material: material) }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: permit, plan: plan) }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: permit, plan: plan, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: permit, plan: plan) }
    func releaseResources(_ c: ManagedDownloadContext) async { await base.releaseResources(c) }
    func begins() -> Int { spans.count }
    func everyBeginLeftTheCardAlone() -> Bool { spans.allSatisfy { $0.before == $0.after } }
}
// Registration intents. The table exists only after the first one was written.
private func bluetoothIntents(_ root: ManagedLibraryRoot) throws -> Int {
    guard try c4Count(root, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return 0 }
    return try c4Count(root, "SELECT count(*) FROM download_registration_handoffs")
}
// The newest attempt that has an intent.
private func newestAttempt(_ root: ManagedLibraryRoot) throws -> UUID {
    let text = try c4Database(root) { try String.fetchOne($0, sql: "SELECT attempt_id FROM download_registration_handoffs ORDER BY rowid DESC LIMIT 1") }
    guard let text, let id = UUID(uuidString: text) else { throw PR46SetupFailure.incompleteControl }
    return id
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
    func policy(batch: BatchID = BatchID(), mode: DownloadRegistrationMode = .ordinary) async throws -> DownloadRegistrationPolicy {
        let review = try await access.makeDownloadReview(authorization)
        return DownloadRegistrationPolicy(library: fixture.library, selections: choices, sessions: review, lists: review, batchID: batch, mode: mode)
    }
    func queue(_ policy: any ManagedDownloadPolicy, journal: TaskJournalDownloadJournal? = nil) async throws -> (queue: DownloadQueue, ids: [UUID]) {
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy, lifecycleJournal: journal)
        var ids: [UUID] = []
        for value in choices {
            ids.append(try await queue.enqueue(DownloadRequest(session: value.session, entry: value.entry,
                                                              candidate: value.candidate, forceDownload: value.forceDownload)))
        }
        return (queue, ids)
    }
    // The user connects again, reads the changed list and chooses one recording from it.
    func chooseAgain(_ name: String) async throws -> Self {
        await access.disconnect()
        let access = self.access, card = try #require(try await batchWhenIdle { try await access.discover() }.first)
        _ = try await batchWhenIdle {
            try await access.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        }
        let snapshot = try await access.refresh().snapshot
        let entry = try #require(snapshot.entries.first { $0.originalName == name })
        let choice = try await access.listing.prepareSelection(entry)
        let authorization = try CardDownloadAuthorization(snapshot: snapshot, targets: [choice.entry],
            outputDirectory: fixture.audio, confirmedTargets: true, confirmedOutput: true)
        return .init(fixture: fixture, radio: radio, access: access, authorization: authorization, choices: [choice],
                     source: try await access.makeDownloadSource(authorization))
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
    // the full check before each file costs in connections.
    @Test(arguments: [2, 6])
    func oneAuthorizationDownloadsAndRegistersEveryRecording(listed: Int) async throws {
        let batch = try await BluetoothBatch.make(listed: listed, files: 2)
        let witness = BeginWitness(try await batch.policy(), radio: batch.radio)
        let (queue, ids) = try await batch.queue(witness), before = await batch.radio.counted()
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
        // One complete check for each file, directly before its request and nowhere else.
        let check = ["count"] + (0..<pages).flatMap { _ in ["window", "count"] }
        #expect(Array(after.order.dropFirst(before.order.count)) == check + ["synthetic-bt-1"] + check + ["synthetic-bt-2"])
        #expect(after.counts - before.counts == 2 * (1 + pages)) // files x counts per list
        #expect(after.windows - before.windows == 2 * pages)
        #expect(after.connections - before.connections == 2 * ((1 + 2 * pages) + 1))
        #expect(await witness.begins() == 2)
        #expect(await witness.everyBeginLeftTheCardAlone())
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
        // The check runs after the second file's intent was written. It holds no receipt.
        #expect(try c4Count(batch.fixture.reference, "SELECT count(*) FROM download_registration_handoffs") == 2)
        #expect(try c4Count(batch.fixture.reference, "SELECT count(*) FROM download_registration_handoffs WHERE state='intended' AND receipt_json IS NULL") == 1)
        // Putting the old card or list back does not revive this authorization.
        await batch.radio.restore()
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(ids[1]) }
        #expect(await queue.snapshot().items.map(\.state) == [.saved, .failed, .failed])
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        await batch.cleanup(queue)
    }

    // The change becomes visible in the middle of a check, usually before a complete new
    // list could be read. Restoring the list must not make the old authorization usable.
    @Test(arguments: ChangeDuringCheck.allCases, Resume.allCases)
    private func aChangeSeenDuringACheckStopsTheRestForGood(change: ChangeDuringCheck, resume: Resume) async throws {
        let batch = try await BluetoothBatch.make()
        await batch.radio.whenFirstFileIsRequested { change.schedule(on: $0) }
        let (queue, ids) = try await batch.queue(batch.policy())
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first), refused = try await pr46Report(second)
        #expect(refused.download == .failed(.interrupted) && refused.attemptCopyFact == .noneFromThisAttempt)
        // The only check comes after the intent, so each of these changes finds one.
        #expect(try c4Count(batch.fixture.reference, "SELECT count(*) FROM download_registration_handoffs") == 2)
        await batch.radio.restore()
        let before = await batch.radio.counted()
        await #expect(throws: DownloadIssue.reselectRequired) {
            switch resume {
            case .retry: try await queue.retry(ids[1])
            case .skip: try await queue.skip(ids[1])
            }
        }
        #expect(await batch.radio.counted() == before)
        #expect(await queue.snapshot().items.map(\.state) == [.saved, .failed, .failed])
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        await batch.cleanup(queue)
    }

    // The authorized count was read, then the connection was lost: still no proof of a change.
    @Test func aLostConnectionAfterTheSameCountAllowsAnExplicitRetry() async throws {
        let batch = try await BluetoothBatch.make()
        await batch.radio.whenFirstFileIsRequested { radio in radio.beforeCount(1) { $0.loseCard() } }
        let (queue, ids) = try await batch.queue(batch.policy()), before = await batch.radio.counted()
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first)
        #expect(try await pr46Report(second).download == .failed(.interrupted))
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        #expect(await batch.radio.counted().counts - before.counts == 3) // two for the first file, one here
        await batch.radio.restore()
        let third = await queue.events(for: ids[2])
        try await queue.retry(ids[1])
        #expect(try await pr46Report(third).attemptCopyFact == .savedRegistered)
        #expect(await batch.radio.counted().downloads == ["synthetic-bt-1", "synthetic-bt-2", "synthetic-bt-3"])
        #expect(try await repairRows(batch.fixture.library) == [3, 3, 3])
        await batch.cleanup(queue)
    }

    // The list changes after `begin` wrote the intent and before the only check. Nothing is
    // requested, the attempt ends with an intent that has no receipt, and the recording can
    // be downloaded after the user has read and chosen from the new list.
    enum Changed: String, CaseIterable, Sendable { case renamed, added, removed }
    enum Retry: String, CaseIterable, Sendable { case warm, cold }
    @Test(arguments: Changed.allCases, [0, 1])
    func aListChangedAfterTheIntentRequestsNothingAndCanBeChosenAgain(change: Changed, target: Int) async throws {
        for retry in Retry.allCases { try await changedAfterTheIntent(change, target: target, retry: retry) }
    }
    private func changedAfterTheIntent(_ kind: Changed, target: Int, retry: Retry) async throws {
        let batch = try await BluetoothBatch.make(), fixture = batch.fixture, library = fixture.library, radio = batch.radio
        let name = batch.choices[target].entry.originalName, stable = batch.choices.map { _ in ItemID() }, batchID = BatchID()
        let change: CardChange = switch kind { case .renamed: .renamed; case .added: .added; case .removed: .removed }
        let base = try await batch.policy(batch: batchID)
        let policy = BeginWitness(base, radio: radio, afterBegin: { current in
            guard current == name else { return }
            if let first = try await library.recordings().first { _ = try await library.setTitle("synthetic-kept-title", for: first.id) }
            await radio.apply(change) // all three leave the first two recordings as they were
        })
        let store = TaskJournalStore(library: library), journal = TaskJournalDownloadJournal(store: store, batchID: batchID)
        let (queue, ids) = try await batch.queue(policy, journal: journal), queued = await queue.snapshot().items
        var approvals: [TaskJournalQueueApproval] = []
        for index in queued.indices { approvals.append(try .init(queued: queued[index], selection: batch.choices[index], stableItemID: stable[index])) }
        try await journal.approve(approvals)
        let saved = await queue.events(for: ids[0]), stopped = await queue.events(for: ids[target])
        try await queue.start()
        let refused = try await pr46Report(stopped), earlier = Array(batch.choices.prefix(target)).map(\.entry.originalName)
        #expect(refused.download == .failed(.interrupted) && refused.attemptCopyFact == .noneFromThisAttempt)
        #expect(await radio.counted().downloads == earlier)
        #expect(await policy.everyBeginLeftTheCardAlone())
        let states: [DownloadItemState] = target == 0 ? [.failed, .waiting, .waiting] : [.saved, .failed, .waiting]
        #expect(await queue.snapshot().items.map(\.state) == states)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: target, inodes: target))
        #expect(try await repairRows(library) == [target, target, target])

        // C2 holds exactly an intent, and the task history has ended with its operation.
        let attempt = AttemptID(try newestAttempt(fixture.reference))
        #expect(await base.observation(for: attempt.rawValue)?.issue == .invalidRequest)
        guard case .bound(let intent, let review) = try await DownloadRegistrationHandoff(library: library).localReview(forAttempt: attempt) else {
            throw PR46SetupFailure.incompleteControl
        }
        #expect(review.receiptObservation == .noReceiptForBoundIntent && review.resolution?.state == .intended)
        let ended = try #require(try await store.history(for: batchID)?.items[target].attempts.last)
        #expect(ended.id == attempt && ended.operationID == intent.operationID && ended.recordingID == nil)
        #expect(ended.checkpoints.last?.phase == .settled && ended.checkpoints.last?.effectiveBytes == 0)
        #expect(ended.reopenState == .requiresRecheck)

        // The old authorization is over, also for the recordings that were still waiting.
        let asked = await radio.counted()
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(ids[target]) }
        #expect(await radio.counted() == asked)
        #expect(await queue.snapshot().items.dropFirst(target).allSatisfy { $0.state == .failed })

        let again = try await batch.chooseAgain(name), nextJournal = TaskJournalDownloadJournal(store: store, batchID: batchID)
        let (next, nextIDs) = try await again.queue(again.policy(batch: batchID, mode: .manualRetry), journal: nextJournal)
        let waiting = try #require(await next.snapshot().items.first)
        let approval = try TaskJournalQueueApproval(queued: waiting, selection: again.choices[0], stableItemID: stable[target], mode: .manualRetry)
        switch retry {
        case .warm: try await nextJournal.authorizeRetry(from: queue, item: ids[target], approval: approval)
        case .cold:
            try await queue.retireLifecycle()
            #expect(await c4Occupancy(library) == nil)
            try await nextJournal.authorizeColdRetry(approval: approval, replacing: attempt)
        }
        let finished = await next.events(for: nextIDs[0])
        try await next.start()
        #expect(try await pr46Report(finished).attemptCopyFact == .savedRegistered)
        #expect(await radio.counted().downloads == earlier + [name])
        #expect(try await store.history(for: batchID)?.items[target].attempts.map(\.ordinal) == [1, 2])
        try await next.retireLifecycle()
        #expect(await c4Occupancy(library) == nil)
        if target == 1 {
            guard case .saved(let copy) = try await pr46Report(saved).download else { throw PR46SetupFailure.incompleteControl }
            #expect(try Data(contentsOf: copy.location) == fixture.bytes)
            let titles = try await library.recordings().filter { $0.originalName == batch.choices[0].entry.originalName }.map(\.title)
            #expect(titles == ["synthetic-kept-title"])
        }
        await next.shutdown(); await batch.cleanup(queue)
    }

    // Already over when the queue starts: refused before an intent, and the card is not asked.
    enum Ended: String, CaseIterable, Sendable { case disconnected, listChanged, selectionSession }
    @Test(arguments: Ended.allCases)
    func anEndedAuthorizationIsRefusedBeforeTheIntentWithoutConnecting(ended: Ended) async throws {
        let batch = try await BluetoothBatch.make(), selected = batch.authorization.snapshot
        let base: DownloadRegistrationPolicy
        switch ended {
        case .disconnected:
            base = try await batch.policy(); await batch.access.disconnect()
        case .listChanged:
            base = try await batch.policy()
            let review = try await batch.access.makeDownloadReview(batch.authorization)
            await batch.radio.beforeCount(1) { $0.apply(.added) }
            await #expect(throws: ListingFailure.countChanged) { try await review.revalidate(selected) }
            await batch.radio.restore()
        case .selectionSession: // the plain session, without any download authorization
            base = DownloadRegistrationPolicy(library: batch.fixture.library, selections: batch.choices,
                                              sessions: batch.access.sessions, lists: batch.access.listing)
            await batch.access.sessions.disconnect()
        }
        let policy = BeginWitness(base, radio: batch.radio), (queue, ids) = try await batch.queue(policy), before = await batch.radio.counted()
        let first = await queue.events(for: ids[0])
        try await queue.start()
        let refused = try await pr46Report(first)
        #expect(refused.download == .failed(.interrupted) && refused.attemptCopyFact == .noneFromThisAttempt)
        #expect(await policy.begins() == 1)
        #expect(try bluetoothIntents(batch.fixture.reference) == 0)
        #expect(await batch.radio.counted() == before)
        #expect(await queue.snapshot().items.map(\.state) == [.failed, .waiting, .waiting])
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
        let policy = try await batch.policy(), (queue, ids) = try await batch.queue(policy)
        let first = await queue.events(for: ids[0]), second = await queue.events(for: ids[1])
        try await queue.start()
        let saved = try await pr46Report(first)
        #expect(try await pr46Report(second).download == .failed(.interrupted))
        try await batch.expectOnlyTheFirstWasDownloaded(saved)
        // Refused by the check itself: an unread list did not pass as an unchanged one. The
        // intent is already there, so only the policy's own refusal can show this.
        #expect(try c4Count(batch.fixture.reference, "SELECT count(*) FROM download_registration_handoffs") == 2)
        let refusedAttempt = try newestAttempt(batch.fixture.reference)
        #expect(await policy.observation(for: refusedAttempt)?.issue == .invalidRequest)
        await batch.radio.restore()
        let before = await batch.radio.counted(), third = await queue.events(for: ids[2])
        try await queue.retry(ids[1])
        #expect(try await pr46Report(third).attemptCopyFact == .savedRegistered)
        let after = await batch.radio.counted()
        #expect(after.downloads == ["synthetic-bt-1", "synthetic-bt-2", "synthetic-bt-3"])
        #expect(after.windows - before.windows == 2) // two files, one check each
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

    @Test func anEndedReviewRefusesWithoutConnecting() async throws {
        let batch = try await BluetoothBatch.make(), review = try await batch.access.makeDownloadReview(batch.authorization)
        let selected = batch.authorization.snapshot, before = await batch.radio.counted()
        await batch.radio.beforeCount(1) { $0.apply(.added) }
        await #expect(throws: ListingFailure.countChanged) { try await review.revalidate(selected) }
        #expect(await batch.radio.counted().connections == before.connections + 1) // the rest was not read
        await batch.radio.restore()
        let ended = await batch.radio.counted()
        await #expect(throws: ListingFailure.sessionChanged) { try await review.revalidate(selected) }
        await #expect(throws: ListingFailure.sessionChanged) { try await review.snapshot() }
        await #expect(throws: SessionFailure.staleSession) { try await review.currentSession() }
        #expect(await batch.radio.counted() == ended)
        // Out of reach, the card would answer with a transport failure if it were asked.
        await batch.radio.loseCard()
        await #expect(throws: ListingFailure.sessionChanged) { try await review.revalidate(selected) }
        await batch.access.disconnect()
        await batch.fixture.cleanup()
    }

    // KoeProbe compares the complete new list with the old one to see what the card kept.
    @Test func aPlainSnapshotStillReadsAChangedList() async throws {
        let batch = try await BluetoothBatch.make(), review = try await batch.access.makeDownloadReview(batch.authorization)
        await batch.radio.beforeCount(2) { $0.apply(.added) }
        await #expect(throws: ListingFailure.countChanged) { try await batch.access.snapshot() }
        #expect(try await review.currentSession() == batch.authorization.snapshot.session) // as before this rule
        #expect(try await batch.access.snapshot().entries.count == 4)
        await #expect(throws: SessionFailure.staleSession) { try await review.currentSession() }
        #expect(try await batch.access.snapshot().entries.count == 4) // also after the downloads have ended
        await batch.access.disconnect()
        await batch.fixture.cleanup()
    }

    @Test func aLateCountOfAnEarlierAuthorizationDoesNotEndTheCurrentOne() async throws {
        let batch = try await BluetoothBatch.make(), gate = PR46Gate(), access = batch.access
        let old = try await access.makeDownloadReview(batch.authorization), selected = batch.authorization.snapshot
        await batch.radio.apply(.added); await batch.radio.holdNextCount(gate)
        let late = Task { try await old.revalidate(selected) }
        try await pr46Bounded { await gate.ready() }
        await access.disconnect(); await batch.radio.restore()
        let card = try #require(try await batchWhenIdle { try await access.discover() }.first)
        _ = try await batchWhenIdle {
            try await access.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        }
        let snapshot = try await access.refresh().snapshot
        let authorization = try CardDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries,
            outputDirectory: batch.fixture.audio, confirmedTargets: true, confirmedOutput: true)
        _ = try await access.makeDownloadSource(authorization)
        let current = try await access.makeDownloadReview(authorization)
        gate.open()
        await #expect(throws: ListingFailure.countChanged) { try await late.value }
        #expect(try await current.revalidate(snapshot).entries == snapshot.entries)
        await access.disconnect()
        await batch.fixture.cleanup()
    }
}
#endif
