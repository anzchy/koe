#if os(macOS)
import Foundation
import Darwin
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

// Offline composition of the finished tickets. SQLite, files and processes are
// real and only KoeKit's public entry points are used; the card is synthetic.
enum C8Setup: Error { case fixture, helperMissing }

let c8Title = "synthetic-c8-user-title"
let c8Names = ["synthetic-c8-1", "synthetic-c8-2", "synthetic-c8-3"]
private let c8Serial = "SYNTHETIC-C8-OFFLINE"

// MARK: synthetic card

struct C8Card: Sendable {
    let sessions: PR46Sessions
    let listing: RecordingListing
    let entries: [RecordingEntry]

    static func defaultEntries() throws -> [RecordingEntry] {
        var result: [RecordingEntry] = []
        for (index, name) in c8Names.enumerated() {
            let size = UInt64(try c4ProcessPayload(index).count)
            result.append(RecordingEntry(index: String(index + 1), originalName: name, recordedTime: "20260101000000", byteCount: size))
        }
        return result
    }
    // A new session and a new complete list, as after reconnecting to the card.
    static func make(inventory: any CandidateInventory, entries: [RecordingEntry]? = nil) async throws -> C8Card {
        let entries = try entries ?? defaultEntries(), traffic = PR46Traffic()
        let context = SessionContext(generation: UUID(), identity: .verifiedSerial(c8Serial),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let sessions = PR46Sessions(context, traffic: traffic)
        // Default ListingConfiguration: the product's own window size and time limits.
        let listing = RecordingListing(sessions: sessions, adapter: PR46ListWire(entries: entries, traffic: traffic), inventory: inventory)
        guard try await listing.refresh().isDownloadReady else { throw C8Setup.fixture }
        return C8Card(sessions: sessions, listing: listing, entries: entries)
    }
    func select(_ index: Int, force: Bool = false) async throws -> ListingSelection {
        try await listing.prepareSelection(entries[index], forceDownload: force)
    }
}

// Logs every request to a file that outlives the process, and checks each
// selection against the live session and list as a real source does.
actor C8Source: DownloadSource {
    enum Hold: Sendable { case nothing, afterPartialBytes(String), beforeRequest(String) }
    private let card: C8Card
    private let baseline: ListSnapshot
    private let log: URL
    private let hold: Hold
    private let gate: PR46Gate
    private var open: [AsyncThrowingStream<DownloadInput, any Error>.Continuation] = []
    init(card: C8Card, baseline: ListSnapshot, log: URL, hold: Hold = .nothing, gate: PR46Gate = PR46Gate()) {
        self.card = card; self.baseline = baseline; self.log = log; self.hold = hold; self.gate = gate
    }
    private func append(_ line: String) throws {
        let fd = Darwin.open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw C8Setup.fixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data((line + "\n").utf8)); try file.synchronize(); try file.close()
    }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification {
        try append("verify " + request.entry.originalName)
        if case .beforeRequest(request.entry.originalName) = hold { await gate.hold() }
        return await DownloadSelectionVerifier(sessions: card.sessions, lists: card.listing, baseline: baseline).check(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        guard let index = c8Names.firstIndex(of: request.entry.originalName) else { throw C8Setup.fixture }
        try append("begin " + request.entry.originalName)
        let parts = try c4ProcessWire(c4ProcessPayload(index))
        let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        if case .afterPartialBytes(request.entry.originalName) = hold {
            pair.continuation.yield(.bytes(attempt: attempt, parts[0]))
            open.append(pair.continuation) // stays open: the rest never arrives
        } else {
            for part in parts { pair.continuation.yield(.bytes(attempt: attempt, part)) }
            pair.continuation.yield(.windowEnded(attempt: attempt)); pair.continuation.finish()
        }
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) {}
}

// MARK: download through the public journal, policy and queue

struct C8Batch: Sendable {
    let queue: DownloadQueue
    let queued: [DownloadItemRecord]
}
func c8Queue(_ library: KoeLibrary, card: C8Card, selections: [ListingSelection], source: C8Source,
             batch: BatchID, mode: DownloadRegistrationMode, journal: TaskJournalDownloadJournal) async throws -> C8Batch {
    let root = await library.root
    let policy = DownloadRegistrationPolicy(library: library, selections: selections, sessions: card.sessions,
                                            lists: card.listing, batchID: batch, mode: mode)
    let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: root).audioDirectory),
                              clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
    for value in selections {
        _ = try await queue.enqueue(DownloadRequest(session: value.session, entry: value.entry,
                                                    candidate: value.candidate, forceDownload: value.forceDownload))
    }
    return C8Batch(queue: queue, queued: await queue.snapshot().items)
}
// One explicitly approved download. `replacing` makes it a manual retry after a restart.
func c8Download(_ library: KoeLibrary, card: C8Card, selection: ListingSelection, log: URL, batch: BatchID = BatchID(),
                item: ItemID = ItemID(), replacing: AttemptID? = nil) async throws -> DownloadReport {
    let mode: DownloadRegistrationMode = replacing != nil ? .manualRetry : (selection.forceDownload ? .forcedDownload : .ordinary)
    let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: batch)
    let source = C8Source(card: card, baseline: selection.userSnapshot, log: log)
    let made = try await c8Queue(library, card: card, selections: [selection], source: source, batch: batch, mode: mode, journal: journal)
    do {
        let approval = try TaskJournalQueueApproval(queued: made.queued[0], selection: selection, stableItemID: item, mode: mode)
        if let replacing { try await journal.authorizeColdRetry(approval: approval, replacing: replacing) }
        else { try await journal.approve([approval]) }
        let events = await made.queue.events(for: made.queued[0].id)
        try await made.queue.start()
        let report = try await c4DurableFinished(events)
        await made.queue.shutdown()
        return report
    } catch { await made.queue.shutdown(); throw error }
}
func c8SavedBytes(_ report: DownloadReport) throws -> Data? {
    guard case .saved(let copy) = report.download else { return nil }
    return try Data(contentsOf: copy.location)
}
func c8CandidateState(_ selection: ListingSelection) -> CandidateState? {
    guard case .candidate(let copy) = selection.candidate else { return nil }
    return copy.state
}

// MARK: private directory owned by one test

// Prefix and marker are the ones StoreParentProcessSupport already accepts.
final class C8Sandbox: Sendable {
    static let prefix = "koe-pr46-", markerName = ".pr46-synthetic-only", markerText = "pr46-synthetic-only\n"
    let location: URL
    let root: ManagedLibraryRoot
    let batchID = BatchID()
    let itemIDs = [ItemID(), ItemID(), ItemID()]
    init() throws {
        location = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(Self.prefix + UUID().uuidString.lowercased(), isDirectory: true)
        root = try ManagedLibraryRoot(location: location.appendingPathComponent("library", isDirectory: true), libraryID: LibraryID())
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data(Self.markerText.utf8).write(to: location.appendingPathComponent(Self.markerName), options: .withoutOverwriting)
    }
    deinit { try? FileManager.default.removeItem(at: location) } // only this test's own directory
    var log: URL { location.appendingPathComponent("traffic.log") }
    var reply: URL { location.appendingPathComponent("reply.json") }
    func traffic() throws -> [String] {
        String(decoding: try Data(contentsOf: log), as: UTF8.self).split(separator: "\n").map(String.init)
    }
    func file(_ copy: LibraryCopy) -> URL { root.location.appendingPathComponent(copy.relativePath.value) }
    func formalFiles() throws -> Int {
        let audio = LibraryLayout(root: root).audioDirectory
        return try FileManager.default.contentsOfDirectory(atPath: audio.path).filter { $0.hasSuffix(".ogg") }.count
    }
}

// The existing command line program. Root builds it before these tests, as for StoreProcessTests.
enum C8CLI {
    static func run(_ command: String, _ box: C8Sandbox, recording: RecordingID? = nil) async throws -> StoreParentObservation {
        try await run(command, root: box.root, sandbox: box.location, recording: recording)
    }
    static func run(_ command: String, root: ManagedLibraryRoot, sandbox: URL, recording: RecordingID? = nil) async throws -> StoreParentObservation {
        var apple = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { apple.deleteLastPathComponent() }
        let program = apple.appendingPathComponent("KoeCLI/.build/debug/KoeCLI")
        guard FileManager.default.isExecutableFile(atPath: program.path) else { throw C8Setup.helperMissing }
        var arguments = ["library", command, root.location.path, root.libraryID.rawValue.uuidString]
        if let recording { arguments.append(recording.rawValue.uuidString) }
        return try await StoreParentProcessSupport.run(StoreParentLaunch(executable: program, arguments: arguments, sandbox: sandbox, seconds: 30))
    }
}

// MARK: child process

enum C8Retention: String, Codable, CaseIterable, Sendable { case unknown, anomalous }
struct C8ChildRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case interrupted, retention, scale }
    let action: Action
    let root: ManagedLibraryRoot
    let batchID: BatchID
    let itemIDs: [ItemID]
    var retention: C8Retention? = nil
    var scaleCount: Int? = nil
    var seconds = 30
}
struct C8RetentionReply: Codable, Sendable {
    let paused: Bool
    let secondSaved: Bool
    let thirdWaiting: Bool
}

enum C8Child {
    private static let variable = "KOE_C8_CHILD_REQUEST"
    private static let ready = Data("C8_CHILD_READY\n".utf8)

    // Starts this same test binary with only C8ChildEntryTests selected.
    static func run(_ request: C8ChildRequest, in box: C8Sandbox, killWhenReady: Bool = false) async throws -> StoreParentObservation {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--test-bundle-path"), arguments.indices.contains(flag + 1) else { throw C8Setup.helperMissing }
        let bundle = arguments[flag + 1]
        let input = box.location.appendingPathComponent("request-" + UUID().uuidString.lowercased() + ".json")
        try JSONEncoder().encode(request).write(to: input, options: .withoutOverwriting)
        var launch = StoreParentLaunch(executable: URL(fileURLWithPath: arguments[0]),
            arguments: ["--test-bundle-path", bundle, "--filter", "C8ChildEntryTests", bundle, "--testing-library", "swift-testing"],
            sandbox: box.location, seconds: request.seconds)
        launch.environment = ProcessInfo.processInfo.environment.merging([variable: input.path, "SWIFT_BACKTRACE": "enable=no"]) { $1 }
        if killWhenReady { launch.killAtReady = ready }
        return try await StoreParentProcessSupport.run(launch)
    }

    // Does nothing in the parent. In a child it never returns.
    static func performIfRequested() async {
        guard let path = ProcessInfo.processInfo.environment[variable] else { return }
        let input = URL(fileURLWithPath: path), sandbox = input.deletingLastPathComponent()
        guard let request = try? accepted(input, in: sandbox) else { _exit(64) }
        alarm(UInt32(request.seconds + 10)) // bounds the child even if its parent has gone
        do {
            switch request.action {
            case .interrupted: try await interrupted(request, sandbox: sandbox)
            case .retention: try await retention(request, sandbox: sandbox)
            case .scale: try await c8MeasureScale(request, reply: sandbox.appendingPathComponent("reply.json"))
            }
            _exit(0)
        } catch { _exit(70) }
    }
    private static func accepted(_ input: URL, in sandbox: URL) throws -> C8ChildRequest {
        let marker = try Data(contentsOf: sandbox.appendingPathComponent(C8Sandbox.markerName))
        guard sandbox.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
              sandbox.lastPathComponent.hasPrefix(C8Sandbox.prefix), marker == Data(C8Sandbox.markerText.utf8) else { throw C8Setup.fixture }
        let request = try JSONDecoder().decode(C8ChildRequest.self, from: Data(contentsOf: input))
        guard request.root.location.standardizedFileURL.path == sandbox.appendingPathComponent("library").path,
              request.itemIDs.count == c8Names.count, (1...300).contains(request.seconds) else { throw C8Setup.fixture }
        return request
    }

    private struct Started: Sendable {
        let queue: DownloadQueue
        let ids: [UUID]
        let first: DownloadReport
        let second: AsyncThrowingStream<DownloadEvent, any Error>
    }
    // Approves all three recordings, saves the first one and gives it a user title.
    private static func start(_ request: C8ChildRequest, library: KoeLibrary, source hold: C8Source.Hold, gate: PR46Gate,
                              log: URL, journal: TaskJournalDownloadJournal) async throws -> Started {
        let card = try await C8Card.make(inventory: LibraryCandidateInventory(library: library))
        var selections: [ListingSelection] = []
        for index in c8Names.indices { selections.append(try await card.select(index)) }
        let source = C8Source(card: card, baseline: selections[0].userSnapshot, log: log, hold: hold, gate: gate)
        let made = try await c8Queue(library, card: card, selections: selections, source: source,
                                     batch: request.batchID, mode: .ordinary, journal: journal)
        var approvals: [TaskJournalQueueApproval] = []
        for (index, queued) in made.queued.enumerated() {
            approvals.append(try TaskJournalQueueApproval(queued: queued, selection: selections[index], stableItemID: request.itemIDs[index]))
        }
        try await journal.approve(approvals)
        let ids = made.queued.map(\.id)
        let events = await made.queue.events(for: ids[0]), second = await made.queue.events(for: ids[1])
        try await made.queue.start()
        let first = try await c4DurableFinished(events)
        guard case .saved = first.download, let recording = first.registration?.recordingID else { throw C8Setup.fixture }
        _ = try await library.setTitle(c8Title, for: RecordingID(recording))
        return Started(queue: made.queue, ids: ids, first: first, second: second)
    }

    // The library already exists. Ends only by the parent's SIGKILL, with part
    // of the second recording received and that progress stored.
    private static func interrupted(_ request: C8ChildRequest, sandbox: URL) async throws {
        let library = try await KoeLibrary.open(.openExisting(request.root))
        let gate = PR46Gate(), stored = AsyncStream<Void>.makeStream(), target = request.itemIDs[1]
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: request.batchID, writeObserver: { write in
            if write.boundary == .checkpointCommitted, write.stableItemID == target, write.checkpoint.effectiveBytes > 0 { stored.continuation.yield(()) }
        })
        let started = try await start(request, library: library, source: .afterPartialBytes(c8Names[1]), gate: gate,
                                      log: sandbox.appendingPathComponent("traffic.log"), journal: journal)
        for await _ in stored.stream { break }
        FileHandle.standardOutput.write(ready)
        while true { try await Task.sleep(for: .seconds(60)); withExtendedLifetime(started) {} }
    }

    // The card check of the first recording fails while the second one is
    // approved but not yet requested. Ends by its own normal exit.
    private static func retention(_ request: C8ChildRequest, sandbox: URL) async throws {
        guard let result = request.retention else { throw C8Setup.fixture }
        let library = try await KoeLibrary.open(.createNew(request.root)), gate = PR46Gate()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: request.batchID)
        let started = try await start(request, library: library, source: .beforeRequest(c8Names[1]), gate: gate,
                                      log: sandbox.appendingPathComponent("traffic.log"), journal: journal)
        await gate.ready()
        guard let registration = started.first.registration, let recording = registration.recordingID, let copy = registration.copyID else { throw C8Setup.fixture }
        let attempt = AttemptID(registration.attemptID), store = RetentionObservationStore(library: library)
        try await store.recordDownload(RetentionDownloadRecord(attemptID: attempt, download: .completeCopySaved,
                                                               recordingID: RecordingID(recording), copyID: CopyID(copy)))
        switch result {
        case .unknown:
            try await store.appendObservation(RetentionObservation(stage: .afterDownload, evidence: .unconfirmed), for: attempt)
            try await started.queue.updateRetention(for: started.ids[0], result: RetentionResult(status: .unknown))
        case .anomalous:
            try await store.appendObservation(RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent), for: attempt)
            try await store.appendObservation(RetentionObservation(stage: .afterReconnect, evidence: .completeComparableAbsent), for: attempt)
            try await started.queue.updateRetention(for: started.ids[0], result: RetentionResult(status: .anomalous))
        }
        gate.open()
        let second = try await c4DurableFinished(started.second)
        let snapshot = await started.queue.snapshot()
        let secondSaved: Bool
        if case .saved = second.download { secondSaved = true } else { secondSaved = false }
        let reply = C8RetentionReply(paused: snapshot.state == .paused, secondSaved: secondSaved, thirdWaiting: snapshot.items[2].state == .waiting)
        await started.queue.shutdown(); await library.close()
        try JSONEncoder().encode(reply).write(to: sandbox.appendingPathComponent("reply.json"), options: .withoutOverwriting)
    }
}
#endif
