#if os(macOS)
import Foundation
import Darwin
import Dispatch
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

// Real process boundaries for the task journal. The parent test starts a copy
// of its own test process, waits until that child has passed a real durable
// boundary, kills only that child, and reads the library back through
// KoeLibrary.open(.openExisting) and TaskJournalStore.history in new processes.

// Durable boundary after which the producer is killed. commitReturnLost is the
// second face of commitUnknown: C2 has committed, but its return never arrives.
enum C4ProcessStage: String, Codable, CaseIterable, Sendable {
    case waiting, connecting, receiving, validating, publishing, commitUnknown, commitReturnLost, registered
}
// Every case is a setup fault. None of them is the behaviour under test.
enum C4ProcessSetup: Error { case fixture, helperMissing, childFailed(Int32), stageNotReached, deadline }

// One lifecycle checkpoint exactly as DownloadQueue handed it to the journal.
struct C4ProcessEmission: Codable, Equatable, Sendable {
    let itemID: UUID
    let attemptID: UUID
    let processEpoch: UUID
    let sequence: UInt64
    let phase: String
    let effectiveBytes: UInt64
    let targetBytes: UInt64
    let operationID: UUID?
    init(_ value: DownloadLifecycleCheckpoint) {
        itemID = value.itemID; attemptID = value.attemptID; processEpoch = value.processEpoch
        sequence = value.sequence; phase = value.phase.rawValue
        effectiveBytes = value.effectiveBytes; targetBytes = value.targetBytes; operationID = value.operationID
    }
    func checkpoint() throws -> DownloadLifecycleCheckpoint {
        guard let value = DownloadLifecyclePhase(rawValue: phase) else { throw C4ProcessSetup.fixture }
        return try .init(itemID: itemID, attemptID: attemptID, processEpoch: processEpoch, sequence: sequence, phase: value,
                         effectiveBytes: effectiveBytes, targetBytes: targetBytes, operationID: operationID)
    }
}
// Written by the producer at the boundary, before it can be killed.
struct C4ProcessWitness: Codable, Sendable {
    let stage: C4ProcessStage
    let processID: Int32
    let runtimeItems: [UUID]
    let emissions: [C4ProcessEmission]
    let waitingAdapterBoundary: Bool
}

// Plain copy of the public history. Nothing is added, defaulted or repaired.
struct C4ProcessHistory: Codable, Equatable, Sendable {
    struct Checkpoint: Codable, Equatable, Sendable {
        let sequence: UInt64
        let phase: String
        let effectiveBytes: UInt64
        let targetBytes: UInt64
        let hasIssue: Bool
    }
    struct Attempt: Codable, Equatable, Sendable {
        let id: UUID
        let ordinal: UInt64
        let processEpoch: UUID
        let historicalMode: String
        let operationID: UUID?
        let recordingID: UUID?
        let reopenState: String
        let factState: String?
        let factOperationID: UUID?
        let factRecovered: Bool?
        let factRecordingID: UUID?
        let factCopyPath: String?
        let checkpoints: [Checkpoint]
    }
    struct Item: Codable, Equatable, Sendable {
        let id: UUID
        let position: UInt64
        let verifiedSerial: String
        let originalName: String
        let recordedTime: String
        let byteCount: UInt64
        let currentAttemptID: UUID?
        let attempts: [Attempt]
    }
    let batchID: UUID
    let libraryID: UUID
    let items: [Item]
    init(_ history: TaskJournalBatchHistory) {
        batchID = history.id.rawValue; libraryID = history.libraryID.rawValue
        items = history.items.map { item in
            Item(id: item.id.rawValue, position: item.position, verifiedSerial: item.source.verifiedSerial,
                 originalName: item.source.originalName, recordedTime: item.source.recordedTime, byteCount: item.source.byteCount,
                 currentAttemptID: item.currentAttemptID?.rawValue, attempts: item.attempts.map(Self.attempt))
        }
    }
    private static func attempt(_ value: TaskJournalAttemptHistory) -> Attempt {
        let fact = value.registration, registration = fact?.registered?.registration
        return Attempt(id: value.id.rawValue, ordinal: value.ordinal, processEpoch: value.processEpoch,
            historicalMode: value.historicalMode.rawValue, operationID: value.operationID?.rawValue,
            recordingID: value.recordingID?.rawValue, reopenState: value.reopenState.rawValue,
            factState: fact?.state.rawValue, factOperationID: fact?.operationID.rawValue, factRecovered: fact?.recovered,
            factRecordingID: registration?.recordingID.rawValue, factCopyPath: registration?.copy.relativePath.value,
            checkpoints: value.checkpoints.map {
                Checkpoint(sequence: $0.sequence, phase: $0.phase.rawValue, effectiveBytes: $0.effectiveBytes,
                           targetBytes: $0.targetBytes, hasIssue: $0.issue != nil)
            })
    }
}

struct C4ProcessRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case produce, history, replay }
    let schema: Int
    let action: Action
    let root: ManagedLibraryRoot
    let batchID: BatchID
    let itemIDs: [ItemID]
    let stage: C4ProcessStage?
    let replay: C4ProcessEmission?
    let reply: String
}
struct C4ProcessReply: Codable, Sendable {
    let processID: Int32
    let issue: StoreIssue?
    let history: C4ProcessHistory?
}

// MARK: synthetic input

// The second recording is larger than the Queue's 65,536-byte progress step, so
// a non-zero partial byte count really becomes durable while receiving.
let c4ProcessPartialBytes = 69_632
let c4ProcessNames = ["synthetic-c4-process-1", "synthetic-c4-process-2", "synthetic-c4-process-3"]

// Synthetic Ogg pages, NOT playable audio. Each recording has its own bytes.
func c4ProcessPayload(_ index: Int) throws -> Data {
    let sizes = index == 1 ? [61_440, 30_000] : [600 + index]
    var result = Data()
    for (number, size) in sizes.enumerated() {
        let table = [UInt8](repeating: 255, count: size / 255) + [UInt8(size % 255)]
        let flags: UInt8 = (number == 0 ? 2 : 0) | (number == sizes.count - 1 ? 4 : 0)
        var page: [UInt8] = Array("OggS".utf8) + [0, flags] + [UInt8](repeating: 0, count: 8)
        page += [0x78, 0x56, 0x34, 0x12, UInt8(number), 0, 0, 0, 0, 0, 0, 0, UInt8(table.count)]
        page += table + [UInt8](repeating: UInt8(65 + index), count: size)
        let checksum = DownloadOgg.pageChecksum(page)
        for offset in 0..<4 { page[22 + offset] = UInt8(truncatingIfNeeded: checksum >> (offset * 8)) }
        result.append(contentsOf: page)
    }
    try DownloadOgg.validate(result)
    return result
}
// One element is one delivery to the Queue. A large file is split exactly at
// c4ProcessPartialBytes; a small one arrives complete in one delivery.
func c4ProcessWire(_ bytes: Data) throws -> [Data] {
    let size = pr46U32(UInt32(bytes.count)), step = 4096
    var parts = [try Frame(command: 0x0245, body: size).encoded()]
    for start in stride(from: 0, to: bytes.count, by: step) {
        let end = min(start + step, bytes.count)
        let frame = try Frame(command: 0x0345, body: pr46U32(UInt32(end)) + bytes.subdata(in: start..<end)).encoded()
        parts[parts.count - 1].append(frame)
        if end == c4ProcessPartialBytes, end < bytes.count { parts.append(Data()) }
    }
    parts[parts.count - 1].append(try Frame(command: 0x0445, body: size).encoded())
    return parts
}

struct C4ProcessListing: Sendable {
    let sessions: PR46Sessions
    let listing: RecordingListing
    let choices: [ListingSelection]
    static func make(inventory: any CandidateInventory = SuppliedCandidateInventory([])) async throws -> C4ProcessListing {
        let traffic = PR46Traffic()
        let context = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-C4-PROCESS"),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let sessions = PR46Sessions(context, traffic: traffic)
        var entries: [RecordingEntry] = []
        for (index, name) in c4ProcessNames.enumerated() {
            entries.append(RecordingEntry(index: String(index + 1), originalName: name, recordedTime: "20260101000000",
                                          byteCount: UInt64(try c4ProcessPayload(index).count)))
        }
        let listing = RecordingListing(sessions: sessions, adapter: PR46ListWire(entries: entries, traffic: traffic),
                                       inventory: inventory)
        guard try await listing.refresh().isDownloadReady else { throw C4ProcessSetup.fixture }
        var choices: [ListingSelection] = []
        for entry in entries { choices.append(try await listing.prepareSelection(entry)) }
        return C4ProcessListing(sessions: sessions, listing: listing, choices: choices)
    }
}

// MARK: bounded files

private func c4ProcessRead(_ location: URL, limit: Int) throws -> Data {
    let fd = Darwin.open(location.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw C4ProcessSetup.fixture }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
          info.st_size > 0, info.st_size <= Int64(limit) else { throw C4ProcessSetup.fixture }
    let data = try file.read(upToCount: limit + 1) ?? Data()
    guard data.count == Int(info.st_size) else { throw C4ProcessSetup.fixture }
    return data
}
// The final name appears only with complete content and never replaces a file.
private func c4ProcessPublish(_ data: Data, to location: URL) throws {
    let draft = location.appendingPathExtension("draft")
    let fd = Darwin.open(draft.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw C4ProcessSetup.fixture }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: data); try file.synchronize(); try file.close()
    guard renamex_np(draft.path, location.path, UInt32(RENAME_EXCL)) == 0 else { throw C4ProcessSetup.fixture }
}

// MARK: fixture owned by the parent

// Same directory prefix and marker as the compiled C4TaskJournalReader, so Root
// can later point that helper at this fixture without a second format.
final class C4ProcessFixture: Sendable {
    static let prefix = "koe-c4-history-"
    static let markerName = ".koe-c4-history-fixture-v1"
    static let markerText = "c4-isolated-history-fixture-v1"
    static let trafficName = "traffic.log"
    let sandbox: URL
    let root: ManagedLibraryRoot
    let batchID = BatchID()
    let itemIDs = [ItemID(), ItemID(), ItemID()]
    init(marker: String = C4ProcessFixture.markerText) throws {
        let sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(C4ProcessFixture.prefix + UUID().uuidString.lowercased(), isDirectory: true)
        self.sandbox = sandbox
        root = try ManagedLibraryRoot(location: sandbox.appendingPathComponent("library", isDirectory: true), libraryID: LibraryID())
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try c4ProcessPublish(Data(marker.utf8), to: sandbox.appendingPathComponent(C4ProcessFixture.markerName))
    }
    deinit { try? FileManager.default.removeItem(at: sandbox) } // only this fixture's own directory
    func audio() throws -> [String: C4FileSnapshot] { try c4Files(root).filter { $0.key.hasPrefix("audio/") } }
    // Written by the synthetic source itself. It survives the producer's death.
    func traffic() throws -> [String] {
        String(decoding: try c4ProcessRead(sandbox.appendingPathComponent(Self.trafficName), limit: 4096), as: UTF8.self)
            .split(separator: "\n").map(String.init)
    }
    func request(_ action: C4ProcessRequest.Action, batch: BatchID? = nil, stage: C4ProcessStage? = nil,
                 replay: C4ProcessEmission? = nil) -> C4ProcessRequest {
        .init(schema: 1, action: action, root: root, batchID: batch ?? batchID, itemIDs: itemIDs, stage: stage, replay: replay,
              reply: "reply-" + UUID().uuidString.lowercased() + ".json")
    }
}

// MARK: parent side

private final class C4ProcessBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var failedToReap = false
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        guard !failedToReap else { throw C4ProcessSetup.deadline }
    }
    func poison() { lock.lock(); defer { lock.unlock() }; failedToReap = true }
}

enum C4ProcessChild {
    static let replied: Int32 = 0, refused: Int32 = 2, notReached: Int32 = 3, setupFailed: Int32 = 4, badRequest: Int32 = 64
    fileprivate static let variable = "KOE_C4_PROCESS_REQUEST"
    fileprivate static let suite = "C4ProcessRecoveryTests"
    private static let seconds = 30
    private static let worker = DispatchQueue(label: "koe.c4.process-parent")
    private static let budget = C4ProcessBudget()

    private struct Running {
        let process: Process
        let ended: DispatchSemaphore
        // Never another process: only the identifier this Process object owns.
        func stop() {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        func killAndReap() throws {
            stop()
            guard ended.wait(timeout: .now() + 5) == .success else {
                C4ProcessChild.budget.poison() // never spawn over an unreaped child
                throw C4ProcessSetup.deadline
            }
        }
    }
    private static func start(_ request: C4ProcessRequest, in fixture: C4ProcessFixture) throws -> Running {
        try budget.check()
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--test-bundle-path"), arguments.indices.contains(flag + 1) else { throw C4ProcessSetup.helperMissing }
        let input = fixture.sandbox.appendingPathComponent("request-" + UUID().uuidString.lowercased() + ".json")
        try c4ProcessPublish(JSONEncoder().encode(request), to: input)
        let process = Process(), ended = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: arguments[0])
        // Only this suite is selected, and its first test ends the process.
        process.arguments = ["--test-bundle-path", arguments[flag + 1], "--filter", suite, arguments[flag + 1], "--testing-library", "swift-testing"]
        process.environment = ProcessInfo.processInfo.environment.merging([variable: input.path, "SWIFT_BACKTRACE": "enable=no"]) { $1 }
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in ended.signal() }
        try process.run()
        return Running(process: process, ended: ended)
    }

    // Independent SQLite oracle shares the SAME bounded parent worker, rather
    // than introducing a nested pool or blocking Swift's cooperative executor.
    static func oracle(_ root: ManagedLibraryRoot, _ query: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do {
                    try budget.check()
                    continuation.resume(returning: try c4ReadInSQLiteProcess(root, query))
                } catch {
                    budget.poison() // legacy oracle timeout may not attest reap
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // Kills the producer only after it has published its witness at the stage.
    // An early exit, a missed stage or the deadline throws and proves nothing.
    static func produceAndKill(_ fixture: C4ProcessFixture, at stage: C4ProcessStage) async throws -> C4ProcessWitness {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do { continuation.resume(returning: try produceBlocking(fixture, at: stage)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    private static func produceBlocking(_ fixture: C4ProcessFixture, at stage: C4ProcessStage) throws -> C4ProcessWitness {
        let request = fixture.request(.produce, stage: stage), witness = fixture.sandbox.appendingPathComponent(request.reply)
        let child = try start(request, in: fixture)
        let deadline = DispatchTime.now() + .seconds(seconds)
        while !FileManager.default.fileExists(atPath: witness.path) {
            if child.ended.wait(timeout: .now() + .milliseconds(20)) == .success {
                let status = child.process.terminationStatus
                throw status == notReached ? C4ProcessSetup.stageNotReached : C4ProcessSetup.childFailed(status)
            }
            guard DispatchTime.now() < deadline else {
                try child.killAndReap()
                throw C4ProcessSetup.deadline
            }
        }
        try child.killAndReap()
        guard child.process.terminationReason == .uncaughtSignal, child.process.terminationStatus == SIGKILL else {
            throw C4ProcessSetup.childFailed(child.process.terminationStatus)
        }
        let value = try JSONDecoder().decode(C4ProcessWitness.self, from: c4ProcessRead(witness, limit: 262_144))
        guard value.stage == stage, value.processID == child.process.processIdentifier else { throw C4ProcessSetup.fixture }
        return value
    }

    // Runs one request to its own end. A signal or a missed deadline throws.
    static func run(_ request: C4ProcessRequest, in fixture: C4ProcessFixture) async throws -> (status: Int32, reply: C4ProcessReply?) {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do { continuation.resume(returning: try runBlocking(request, in: fixture)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    private static func runBlocking(_ request: C4ProcessRequest, in fixture: C4ProcessFixture) throws -> (status: Int32, reply: C4ProcessReply?) {
        let child = try start(request, in: fixture)
        guard child.ended.wait(timeout: .now() + .seconds(seconds)) == .success else {
            try child.killAndReap()
            throw C4ProcessSetup.deadline
        }
        guard child.process.terminationReason == .exit else { throw C4ProcessSetup.childFailed(child.process.terminationStatus) }
        let output = fixture.sandbox.appendingPathComponent(request.reply)
        guard FileManager.default.fileExists(atPath: output.path) else { return (child.process.terminationStatus, nil) }
        let reply = try JSONDecoder().decode(C4ProcessReply.self, from: c4ProcessRead(output, limit: 1_048_576))
        guard reply.processID == child.process.processIdentifier else { throw C4ProcessSetup.fixture }
        return (child.process.terminationStatus, reply)
    }
}

// MARK: child side

extension C4ProcessChild {
    // First statement of every test in the suite. In the parent it does
    // nothing. In a child it never returns, so no other test ever runs there.
    static func performIfRequested() async {
        guard let path = ProcessInfo.processInfo.environment[variable] else { return }
        alarm(UInt32(seconds + 10)) // bounds the child even if its parent has gone
        guard let (request, sandbox) = try? accepted(URL(fileURLWithPath: path)) else { _exit(badRequest) }
        let output = sandbox.appendingPathComponent(request.reply)
        switch request.action {
        case .produce:
            do { try await C4ProcessProducer.run(request, sandbox: sandbox, witness: output) } catch { _exit(setupFailed) }
            _exit(notReached) // the Queue finished without ever holding at the stage
        case .history, .replay:
            var issue: StoreIssue?, history: C4ProcessHistory?
            do {
                let library = try await KoeLibrary.open(.openExisting(request.root))
                do {
                    let store = TaskJournalStore(library: library)
                    if request.action == .history {
                        history = try await store.history(for: request.batchID).map { C4ProcessHistory($0) }
                    } else {
                        guard let replay = request.replay else { _exit(badRequest) }
                        try await TaskJournalDownloadJournal(store: store, batchID: request.batchID).record(replay.checkpoint())
                    }
                } catch { issue = error as? StoreIssue ?? .storageUnavailable }
                await library.close()
            } catch { issue = error as? StoreIssue ?? .storageUnavailable }
            let reply = C4ProcessReply(processID: getpid(), issue: issue, history: history)
            guard let data = try? JSONEncoder().encode(reply), data.count <= 1_048_576,
                  (try? c4ProcessPublish(data, to: output)) != nil else { _exit(setupFailed) }
            _exit(issue == nil ? replied : refused)
        }
    }
    // Accepts only a private, marked fixture directly inside the temporary directory.
    private static func accepted(_ input: URL) throws -> (C4ProcessRequest, URL) {
        let sandbox = input.deletingLastPathComponent()
        var info = stat()
        guard sandbox.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
              sandbox.lastPathComponent.hasPrefix(C4ProcessFixture.prefix),
              lstat(sandbox.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              try c4ProcessRead(sandbox.appendingPathComponent(C4ProcessFixture.markerName), limit: 128) == Data(C4ProcessFixture.markerText.utf8) else {
            throw C4ProcessSetup.fixture
        }
        let request = try JSONDecoder().decode(C4ProcessRequest.self, from: c4ProcessRead(input, limit: 65_536))
        guard request.schema == 1, request.root.location.path == sandbox.appendingPathComponent("library").path,
              request.itemIDs.count == c4ProcessNames.count,
              request.reply.hasPrefix("reply-"), !request.reply.contains("/") else { throw C4ProcessSetup.fixture }
        return (request, sandbox)
    }
}

// Collects what the live Queue emitted and announces the boundary once.
private final class C4ProcessRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let stage: C4ProcessStage
    private let witness: URL
    private var runtimeItems: [UUID] = []
    private var emissions: [C4ProcessEmission] = []
    private var commits = 0
    private var waitingAdapterBoundary = false
    init(stage: C4ProcessStage, witness: URL) { self.stage = stage; self.witness = witness }
    func items(_ values: [UUID]) { lock.lock(); defer { lock.unlock() }; runtimeItems = values }
    func note(_ value: DownloadLifecycleCheckpoint) { lock.lock(); defer { lock.unlock() }; emissions.append(.init(value)) }
    func markWaitingAdapter() { lock.lock(); defer { lock.unlock() }; waitingAdapterBoundary = true }
    func isSecondCommit() -> Bool { lock.lock(); defer { lock.unlock() }; commits += 1; return commits == 2 }
    private func announce() {
        lock.lock()
        let value = C4ProcessWitness(stage: stage, processID: getpid(), runtimeItems: runtimeItems, emissions: emissions, waitingAdapterBoundary: waitingAdapterBoundary)
        lock.unlock()
        guard let data = try? JSONEncoder().encode(value), (try? c4ProcessPublish(data, to: witness)) != nil else { _exit(C4ProcessChild.setupFailed) }
    }
    // Both holds last until the parent's SIGKILL or this child's own alarm.
    func hold() async -> Never {
        announce()
        while true { try? await Task.sleep(for: .seconds(60)) }
    }
    func holdThread() -> Never {
        announce()
        while true { _ = Darwin.sleep(60) }
    }
}

private actor C4ProcessSource: DownloadSource {
    private let payloads: [String: Data]
    private let log: URL
    init(payloads: [String: Data], log: URL) { self.payloads = payloads; self.log = log }
    private func append(_ line: String) throws {
        let fd = Darwin.open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw C4ProcessSetup.fixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data((line + "\n").utf8)); try file.synchronize(); try file.close()
    }
    func verify(_ request: DownloadRequest) throws -> DownloadVerification {
        try append("verify " + request.entry.originalName)
        return .unchanged
    }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        guard let bytes = payloads[request.entry.originalName] else { throw C4ProcessSetup.fixture }
        try append("begin " + request.entry.originalName)
        let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        for part in try c4ProcessWire(bytes) { pair.continuation.yield(.bytes(attempt: attempt, part)) }
        pair.continuation.yield(.windowEnded(attempt: attempt)); pair.continuation.finish()
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) {}
}

// Forwards everything to the real adapter. Non-waiting stages hold after it
// returns; waiting holds inside its actual post-commit observer, before connecting.
private actor C4ProcessStageJournal: DownloadLifecycleJournal {
    private let adapter: TaskJournalDownloadJournal
    private let stage: C4ProcessStage
    private let recorder: C4ProcessRecorder
    private var target: TaskJournalQueueApproval?
    init(adapter: TaskJournalDownloadJournal, stage: C4ProcessStage, recorder: C4ProcessRecorder) {
        self.adapter = adapter; self.stage = stage; self.recorder = recorder
    }
    func arm(_ approval: TaskJournalQueueApproval) { target = approval }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        recorder.note(checkpoint)
        guard let target, checkpoint.itemID == target.runtimeItemID else { try await adapter.record(checkpoint); return }
        try await adapter.record(checkpoint)
        if reached(checkpoint) { await recorder.hold() }
    }
    private func reached(_ value: DownloadLifecycleCheckpoint) -> Bool {
        switch stage {
        case .waiting, .commitReturnLost: false
        case .connecting: value.phase == .connecting && value.operationID == nil
        case .receiving: value.phase == .receiving && value.effectiveBytes > 0
        case .validating: value.phase == .validating
        case .publishing: value.phase == .publishing
        case .commitUnknown: value.phase == .commitUnknown
        case .registered: value.phase == .settled && value.registration?.state == .registered
        }
    }
}

private enum C4ProcessProducer {
    // Item 1 is really saved and registered first, item 2 stops at the stage,
    // and item 3 stays approved but never started. Returns only on a miss.
    static func run(_ request: C4ProcessRequest, sandbox: URL, witness: URL) async throws {
        guard let stage = request.stage else { throw C4ProcessSetup.fixture }
        let recorder = C4ProcessRecorder(stage: stage, witness: witness)
        let listing = try await C4ProcessListing.make()
        let library = try await KoeLibrary.open(.createNew(request.root))
        var payloads: [String: Data] = [:]
        for (index, name) in c4ProcessNames.enumerated() { payloads[name] = try c4ProcessPayload(index) }
        let policy = DownloadRegistrationPolicy(library: library, selections: listing.choices, sessions: listing.sessions,
            lists: listing.listing, batchID: request.batchID, observer: { boundary, _ in
                // SQLite has committed the registration; its return is lost here.
                if stage == .commitReturnLost, boundary == .transactionCommitted, recorder.isSecondCommit() { recorder.holdThread() }
            })
        let store = TaskJournalStore(library: library)
        let adapter = TaskJournalDownloadJournal(store: store, batchID: request.batchID, writeObserver: { observation in
            if stage == .waiting, observation.boundary == .waitingCommitted,
               observation.stableItemID == request.itemIDs[1], observation.persistedSequence == 1 {
                recorder.markWaitingAdapter()
                await recorder.hold()
            }
        })
        let journal = C4ProcessStageJournal(adapter: adapter, stage: stage, recorder: recorder)
        let queue = DownloadQueue(source: C4ProcessSource(payloads: payloads, log: sandbox.appendingPathComponent(C4ProcessFixture.trafficName)),
            directory: try DownloadDirectory(root: LibraryLayout(root: request.root).audioDirectory), clock: PR46Clock(),
            managedPolicy: policy, lifecycleJournal: journal)
        var runtime: [UUID] = []
        for choice in listing.choices {
            runtime.append(try await queue.enqueue(DownloadRequest(session: choice.session, entry: choice.entry,
                candidate: choice.candidate, forceDownload: choice.forceDownload)))
        }
        let queued = await queue.snapshot().items
        guard queued.map(\.id) == runtime, queued.count == request.itemIDs.count else { throw C4ProcessSetup.fixture }
        var approvals: [TaskJournalQueueApproval] = []
        for (index, item) in queued.enumerated() {
            approvals.append(try TaskJournalQueueApproval(queued: item, selection: listing.choices[index], stableItemID: request.itemIDs[index]))
        }
        try await adapter.approve(approvals)
        await journal.arm(approvals[1])
        recorder.items(runtime)
        let first = await queue.events(for: runtime[0]), second = await queue.events(for: runtime[1])
        try await queue.start()
        let report = try await c4DurableFinished(first)
        guard case .saved = report.download, report.registration?.state == .registered else { throw C4ProcessSetup.fixture }
        _ = try await c4DurableFinished(second)
    }
}
#endif
