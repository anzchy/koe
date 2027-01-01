#if os(macOS)
import Foundation
import Darwin
import Testing
import GRDB
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
@testable import KoeStore

// The card as it really behaves: from the moment the hotspot is switched on, every
// session or list request over Bluetooth fails. All storage below is real SQLite.
private actor BatchLink: HotspotLink {
    private let traffic: PR46Traffic
    private let pair = AsyncThrowingStream<HotspotReply, Error>.makeStream()
    init(_ traffic: PR46Traffic) { self.traffic = traffic }
    func replies() -> AsyncThrowingStream<HotspotReply, Error> { pair.stream }
    func write(command: UInt16, body: Data, submission: UUID) async -> SendOutcome {
        if body == Data([1]) { await traffic.disconnect() }
        pair.continuation.yield(HotspotReply(submission: submission, isOn: body == Data([1]))); return .sent
    }
    func lose() { pair.continuation.finish(throwing: BluetoothFailure.disconnected) }
}
private actor BatchNetwork: WiFiByteConnecting {
    private let wire: Data
    private let afterFile: @Sendable () async -> Void
    private var opened = 0
    private var names: [String] = []
    init(_ bytes: Data, afterFile: @escaping @Sendable () async -> Void) {
        func frame(_ type: UInt32, _ body: Data) -> Data {
            Data(repeating: 0xfc, count: 4) + pr46U32(type) + pr46U32(UInt32(body.count)) + pr46U32(0) + body
        }
        wire = frame(2, pr46U32(UInt32(bytes.count))) + frame(3, bytes) + frame(5, Data())
        self.afterFile = afterFile
    }
    func connect(to endpoint: WiFiEndpoint, timeout: Duration) -> any WiFiByteStream {
        opened += 1
        return BatchStream(wire, requested: { await self.note($0) }, afterFile: afterFile)
    }
    private func note(_ name: String) { names.append(name) }
    func connections() -> Int { opened }
    func requestedNames() -> [String] { names }
}
private actor BatchStream: WiFiByteStream {
    private var rest: Data
    private var closed = false
    private let requested: @Sendable (String) async -> Void
    private let afterFile: @Sendable () async -> Void
    init(_ wire: Data, requested: @escaping @Sendable (String) async -> Void, afterFile: @escaping @Sendable () async -> Void) {
        rest = wire; self.requested = requested; self.afterFile = afterFile
    }
    func send(_ bytes: Data) async { await requested(String(decoding: bytes.dropFirst(16), as: UTF8.self)) }
    func receive(upTo maximum: Int) -> Data? {
        guard !rest.isEmpty else { return nil }
        let part = Data(rest.prefix(maximum)); rest = Data(rest.dropFirst(maximum)); return part
    }
    func close() async { guard !closed else { return }; closed = true; await afterFile() }
}
private struct BatchCard: Sendable {
    let fixture: PR46Fixture
    let link: BatchLink
    let hotspot: HotspotController
    let network: BatchNetwork
    let source: WiFiDownloadSource
    init(_ fixture: PR46Fixture, baseline: ListSnapshot? = nil, lifetime: Duration = .seconds(120), losesHotspotAfterFile: Bool = false) {
        let link = BatchLink(fixture.traffic), hotspot = HotspotController(link: link)
        self.fixture = fixture; self.link = link; self.hotspot = hotspot
        network = BatchNetwork(fixture.bytes, afterFile: {
            if losesHotspotAfterFile { await Self.lose(link, hotspot) }
        })
        source = WiFiDownloadSource(
            verifier: DownloadSelectionVerifier(sessions: fixture.sessions, lists: fixture.listing, baseline: baseline ?? fixture.choices[0].userSnapshot),
            hotspot: hotspot, hotspotSession: fixture.sessions.context, network: network,
            endpoint: { try WiFiEndpoint(cardAddress: "127.0.0.1") }, timing: WiFiDownloadTiming(approvalLifetime: lifetime))
    }
    static func lose(_ link: BatchLink, _ hotspot: HotspotController) async {
        await link.lose()
        while await hotspot.isOpen { await Task.yield() }
    }
    func approve(_ requests: [DownloadRequest]) async throws -> WiFiBatchApproval {
        guard case .unchanged = await source.approve(requests), let approval = await source.approvedBatch else { throw PR46SetupFailure.incompleteControl }
        return approval
    }
}
private func batchRequest(_ value: ListingSelection) -> DownloadRequest {
    DownloadRequest(session: value.session, entry: value.entry, candidate: value.candidate, forceDownload: value.forceDownload)
}
// Durable download intents. Zero means the policy refused before recording anything.
private func batchIntents(_ library: KoeLibrary) async throws -> Int {
    try await library.withValidatedDatabase { db in try db.validatedRead { connection in
        let installed = try Int.fetchOne(connection, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") ?? 0
        return installed == 0 ? 0 : try Int.fetchOne(connection, sql: "SELECT count(*) FROM download_registration_handoffs") ?? -1
    } }
}

@Suite(.storeExecutor) struct WiFiBatchApprovalTests {
    // Control: proves that this card really refuses list reads while the hotspot is
    // open, so the next test cannot pass by reading the list after all.
    @Test func perFileListCheckCannotWorkWhileTheHotspotIsOpen() async throws {
        let fixture = try await PR46Fixture.make(count: 1), card = BatchCard(fixture)
        _ = try await card.approve([fixture.request()])
        let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: fixture.policy())
        let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
        try await card.hotspot.open()
        try await queue.start(); let report = try await pr46Report(events)
        #expect(report.download == .failed(.interrupted))
        #expect(await card.network.connections() == 0)
        #expect(try await batchIntents(fixture.library) == 0)
        #expect(await card.hotspot.close() == .closed)
        await queue.shutdown(); await fixture.cleanup()
    }

    // C4 journal + C6 fault policy + C2 registration, all real, on the Wi-Fi path.
    @Test func approvedBatchIsJournaledAndRegisteredWithoutAnyCardListRead() async throws {
        let fixture = try await PR46Fixture.make(count: 2), card = BatchCard(fixture), batch = BatchID()
        let requests = [fixture.request(0), fixture.request(1)], approval = try await card.approve(requests)
        let recorder = DownloadStorageFaultRecorder()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: fixture.library), batchID: batch)
        let policy = DownloadRegistrationPolicy(library: fixture.library, selections: fixture.choices, approvedBatch: approval, batchID: batch)
        let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: fixture.audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: policy, recorder: recorder), lifecycleJournal: journal)
        var streams: [AsyncThrowingStream<DownloadEvent, any Error>] = []
        for request in requests { streams.append(await queue.events(for: try await queue.enqueue(request))) }
        let queued = await queue.snapshot().items
        try await journal.approve([try .init(queued: queued[0], selection: fixture.choices[0]), try .init(queued: queued[1], selection: fixture.choices[1])])
        try await card.hotspot.open()
        let atOpening = await fixture.traffic.snapshot()
        try await queue.start()
        for stream in streams {
            let report = try await pr46Report(stream)
            #expect(report.registration?.permitsContinuation == true && report.attemptCopyFact == .savedRegistered)
            guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
            #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        }
        #expect(await fixture.traffic.snapshot() == atOpening) // zero session or list requests
        #expect(await card.network.requestedNames() == requests.map(\.entry.originalName))
        #expect(recorder.records().isEmpty)
        #expect(try await repairRows(fixture.library) == [2, 2, 2])
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 2, inodes: 2))
        let history = try #require(try await TaskJournalStore(library: fixture.library).history(for: batch))
        #expect(history.items.map(\.attempts.count) == [1, 1])
        #expect(history.items.allSatisfy { $0.attempts.first?.reopenState == .registered && $0.attempts.first?.operationID != nil })
        #expect(await card.hotspot.close() == .closed)
        await queue.shutdown(); await fixture.cleanup()
    }

    enum Refusal: String, CaseIterable, Sendable {
        case neverOpened, closed, lost, expired, superseded, otherSelection, otherList, otherCard
    }
    @Test(arguments: Refusal.allCases)
    func anApprovalThatDoesNotHoldRefusesBeforeAnyRecordOrRequest(refusal: Refusal) async throws {
        let fixture = try await PR46Fixture.make(count: 2)
        let card = BatchCard(fixture, lifetime: refusal == .expired ? .milliseconds(1) : .seconds(120))
        var chosen = fixture.choices[0]
        // Real selections from another complete list, or from another verified card.
        func select(_ sessions: PR46Sessions, _ entries: [RecordingEntry]) async throws -> ListingSelection {
            let listing = RecordingListing(sessions: sessions, adapter: PR46ListWire(entries: entries, traffic: fixture.traffic), inventory: SuppliedCandidateInventory())
            guard try await listing.refresh().isDownloadReady else { throw PR46SetupFailure.incompleteControl }
            return try await listing.prepareSelection(entries[0])
        }
        let entries = fixture.choices.map(\.entry)
        switch refusal {
        case .otherSelection: chosen = fixture.choices[1]
        case .otherList:
            chosen = try await select(fixture.sessions, entries + [RecordingEntry(index: "3", originalName: "synthetic-later",
                recordedTime: "20260102000000", byteCount: UInt64(fixture.bytes.count))])
            #expect(batchRequest(chosen) == fixture.request(0)) // only the list differs
        case .otherCard:
            let other = SessionContext(generation: fixture.sessions.context.generation, identity: .verifiedSerial("SYNTHETIC-OTHER"), firmware: fixture.sessions.context.firmware)
            chosen = try await select(PR46Sessions(other, traffic: fixture.traffic), entries)
        default: break
        }
        let approval = try await card.approve([fixture.request(0)])
        if refusal == .superseded { _ = try await card.approve([fixture.request(0)]) }
        if refusal == .expired { try await ContinuousClock().sleep(for: .milliseconds(20)) }
        if refusal != .neverOpened { try await card.hotspot.open() }
        if refusal == .closed { #expect(await card.hotspot.close() == .closed) }
        if refusal == .lost { await BatchCard.lose(card.link, card.hotspot) }

        let recorder = DownloadStorageFaultRecorder()
        let policy = DownloadRegistrationPolicy(library: fixture.library, selections: [chosen], approvedBatch: approval)
        let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: fixture.audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: policy, recorder: recorder))
        let id = try await queue.enqueue(batchRequest(chosen)), events = await queue.events(for: id)
        try await queue.start(); let report = try await pr46Report(events)
        #expect(report.download == .failed(.interrupted) && report.attemptCopyFact == .noneFromThisAttempt)
        #expect(await card.network.connections() == 0)
        #expect(try await batchIntents(fixture.library) == 0)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 0, inodes: 0))
        #expect(recorder.records().isEmpty) // a refused approval is not a storage fault
        _ = await card.hotspot.close()
        await queue.shutdown(); await fixture.cleanup()
    }

    @Test func hotspotLostBetweenFilesKeepsTheFirstAndNeverRequestsTheSecond() async throws {
        let fixture = try await PR46Fixture.make(count: 2), card = BatchCard(fixture, losesHotspotAfterFile: true)
        let approval = try await card.approve([fixture.request(0), fixture.request(1)])
        let policy = DownloadRegistrationPolicy(library: fixture.library, selections: fixture.choices, approvedBatch: approval)
        let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy)
        let first = await queue.events(for: try await queue.enqueue(fixture.request(0)))
        let second = await queue.events(for: try await queue.enqueue(fixture.request(1)))
        try await card.hotspot.open(); try await queue.start()
        #expect(try await pr46Report(first).attemptCopyFact == .savedRegistered)
        let refused = try await pr46Report(second)
        #expect(refused.download == .failed(.interrupted) && refused.attemptCopyFact == .noneFromThisAttempt)
        #expect(await card.network.requestedNames() == [fixture.request(0).entry.originalName])
        #expect(try await batchIntents(fixture.library) == 1)
        #expect(try await repairRows(fixture.library) == [1, 1, 1])
        #expect(await card.hotspot.close() == .unknown(.connectionLost))
        await queue.shutdown(); await fixture.cleanup()
    }

    // Real directory refusals: the library rules still decide, and are named by C6.
    @Test(arguments: [true, false])
    func storageRefusalsStillStopTheApprovedBatch(beforeRequest: Bool) async throws {
        let fixture = try await PR46Fixture.make(count: 2), card = BatchCard(fixture), audio = fixture.audio
        let state = fixture.reference.location.appendingPathComponent("state")
        defer { _ = chmod(state.path, 0o700) }
        let approval = try await card.approve([fixture.request(0), fixture.request(1)]), recorder = DownloadStorageFaultRecorder()
        let policy = DownloadRegistrationPolicy(library: fixture.library, selections: fixture.choices, approvedBatch: approval,
            observer: { phase, _ in if !beforeRequest, phase == .directorySynced { repairMode(state, 0o500) } })
        let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: policy, recorder: recorder))
        let events = await queue.events(for: try await queue.enqueue(fixture.request(0))), next = try await queue.enqueue(fixture.request(1))
        try await card.hotspot.open()
        if beforeRequest { repairMode(state, 0o500) }
        try await queue.start(); let report = try await pr46Report(events)
        let stage: DownloadStorageStage = beforeRequest ? .libraryPreflight : .registration
        let fact: DownloadAttemptCopyFact = beforeRequest ? .noneFromThisAttempt : .savedRegistrationUnconfirmed
        #expect(recorder.records().first?.stage == stage)
        #expect(report.attemptCopyFact == fact)
        #expect(await card.network.connections() == (beforeRequest ? 0 : 1))
        #expect(await queue.report(for: next) == nil) // the queue stopped
        #expect(await card.hotspot.close() == .closed)
        await queue.shutdown(); repairMode(state, 0o700); await fixture.cleanup()
    }

    // A reviewed C4 retry gets its own list check, approval and hotspot.
    @Test func coldRetryRunsOverWiFiUnderANewApproval() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), fixture = old.fixture
        try await old.queue.retireLifecycle()
        let previous = try await old.currentAttempt(), fresh = try await old.fresh(), request = batchRequest(fresh)
        let card = BatchCard(fixture, baseline: fresh.userSnapshot), approval = try await card.approve([request])
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: fixture.library), batchID: old.batch)
        let policy = DownloadRegistrationPolicy(library: fixture.library, selections: [fresh], approvedBatch: approval, batchID: old.batch, mode: .manualRetry)
        let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy, lifecycleJournal: journal)
        let events = await queue.events(for: try await queue.enqueue(request))
        let queued = try #require(await queue.snapshot().items.first)
        try await card.hotspot.open()
        let atOpening = await fixture.traffic.snapshot()
        try await journal.authorizeColdRetry(approval: try .init(queued: queued, selection: fresh, stableItemID: old.stable, mode: .manualRetry), replacing: previous)
        try await queue.start(); let report = try await pr46Report(events)
        #expect(report.attemptCopyFact == .savedRegistered)
        #expect(await fixture.traffic.snapshot() == atOpening)
        #expect(await card.network.requestedNames() == [fresh.entry.originalName])
        let item = try await old.item()
        #expect(item.attempts.count == 2 && item.currentAttemptID != previous && item.attempts.last?.reopenState == .registered)
        #expect(await card.hotspot.close() == .closed)
        await queue.shutdown(); await old.cleanup()
    }

    // The same run of the App: the failed queue and its journal are still there, and hand
    // their recording over to a queue with its own list check, approval and hotspot.
    @Test func anExpiredApprovalIsReplacedByANewOneWithoutARestart() async throws {
        let fixture = try await PR46Fixture.make(count: 1), batch = BatchID(), item = ItemID(), selection = fixture.choices[0]
        func run(_ card: BatchCard, _ mode: DownloadRegistrationMode) async throws -> (DownloadQueue, TaskJournalDownloadJournal, UUID, TaskJournalQueueApproval) {
            let approval = try await card.approve([fixture.request()])
            let policy = DownloadRegistrationPolicy(library: fixture.library, selections: [selection], approvedBatch: approval, batchID: batch, mode: mode)
            let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: fixture.library), batchID: batch)
            let queue = DownloadQueue(source: card.source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy, lifecycleJournal: journal)
            let id = try await queue.enqueue(fixture.request())
            let queued = try #require(await queue.snapshot().items.first)
            return (queue, journal, id, try .init(queued: queued, selection: selection, stableItemID: item, mode: mode))
        }
        let late = BatchCard(fixture, lifetime: .milliseconds(1))
        let (first, firstJournal, firstID, firstApproval) = try await run(late, .ordinary)
        try await firstJournal.approve([firstApproval])
        try await ContinuousClock().sleep(for: .milliseconds(20))
        try await late.hotspot.open()
        let refused = await first.events(for: firstID)
        try await first.start()
        let refusal = try await pr46Report(refused)
        #expect(refusal.download == .failed(.interrupted) && refusal.attemptCopyFact == .noneFromThisAttempt)
        #expect(await late.network.connections() == 0)
        #expect(await late.hotspot.close() == .closed)
        await fixture.traffic.reconnect()

        let fresh = BatchCard(fixture)
        let (second, secondJournal, secondID, secondApproval) = try await run(fresh, .manualRetry)
        try await secondJournal.authorizeRetry(from: first, item: firstID, approval: secondApproval)
        try await fresh.hotspot.open()
        let events = await second.events(for: secondID)
        try await second.start()
        #expect(try await pr46Report(events).attemptCopyFact == .savedRegistered)
        #expect(await fresh.network.requestedNames() == [selection.entry.originalName])
        let history = try #require(try await TaskJournalStore(library: fixture.library).history(for: batch))
        #expect(history.items.map(\.attempts.count) == [2])
        #expect(try await repairRows(fixture.library) == [1, 1, 1])
        #expect(await fresh.hotspot.close() == .closed)
        await first.shutdown(); await second.shutdown(); await fixture.cleanup()
    }
}
#endif
