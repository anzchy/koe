#if os(macOS)
import Foundation
import Dispatch
import Darwin
import SQLite3
import KoeDownload
import KoeStore
import KoeSession
import KoeProtocol
import KoeTestSupport

// Host-only, explicitly guarded experiment. No default library/device fallback.
enum PublicationBoundaryFixture {
    static let marker = ".koe-c2-publication-test-v1"
    static let markerBytes = Data("koe-c2-publication-test-v1\n".utf8)
    static func run(_ arguments: [String]) async -> Int32? {
        if arguments.first == "--c2-managed-publication-test-v1" { return await ManagedPublicationFixture.run(arguments) }
        guard arguments.first == "--c2-publication-test-v1" else { return nil }
        let acquired: (PublicationFixtureRoot, PublicationFixtureRequest)
        do { acquired = try PublicationFixtureRoot.acquire(arguments) }
        catch {
            FileHandle.standardError.write(Data("C2_PUBLICATION_REFUSED\n".utf8)); return 78
        }
        let (root, request) = acquired
        guard request.scenario.original else { FileHandle.standardError.write(Data("C2_PUBLICATION_REFUSED\n".utf8)); return 78 }
        do {
            let result = try await PublicationExperiment.run(root: root.location, request: request)
            try root.writeResult(JSONEncoder().encode(result))
            print("C2_PUBLICATION outcome=\(result.outcome)")
            return result.outcome == "observed" ? 0 : 1
        } catch {
            FileHandle.standardError.write(Data("C2_PUBLICATION_SETUP_FAILED\n".utf8)); return 1
        }
    }
}
private enum PublicationFixtureFailure: Error { case invalidFixture, setup }
private enum PublicationScenario: String, Codable, Sendable {
    case ordinary, getterReentry, cancelReceipt, cancelRegistration, heldDatabase
    case crashIntentBefore, crashIntentAfter, crashReceiptBefore, crashReceiptAfter, crashBeforePublication
    case crashLinkedBeforeUnlink, crashDirectorySynced, crashReuseBeforeDiscard, crashTransactionBeforeCommit, crashTransactionCommitted
    case crashCompletionBefore, crashCompletionAfter, recover1, recover2
    var original: Bool { [.ordinary,.getterReentry,.cancelReceipt,.cancelRegistration,.heldDatabase].contains(self) }
    var recovery: Bool { self == .recover1 || self == .recover2 }
    var boundary: ManagedPublicationBoundary? {
        switch self {
        case .crashIntentBefore: return .intentBefore
        case .crashIntentAfter: return .intentAfter
        case .crashReceiptBefore: return .receiptBefore
        case .crashReceiptAfter: return .receiptAfter
        case .crashBeforePublication: return .beforePublication
        case .crashLinkedBeforeUnlink: return .linkedBeforeUnlink
        case .crashDirectorySynced: return .directorySynced
        case .crashReuseBeforeDiscard: return .reuseBeforeDiscard
        case .crashTransactionBeforeCommit: return .transactionBeforeCommit
        case .crashTransactionCommitted: return .transactionCommitted
        case .crashCompletionBefore: return .beforeCompletion
        case .crashCompletionAfter: return .completionAfter
        default: return nil
        }
    }
    var cancellation: Bool { self == .cancelReceipt || self == .cancelRegistration }
}
private struct PublicationFixtureRequest: Codable, Sendable {
    let version: Int
    let mode: DownloadHandoffExperimentMode
    let scenario: PublicationScenario
}
private final class PublicationFixtureRoot: @unchecked Sendable {
    private let outputLock = NSLock()
    let location: URL
    private let fd: Int32
    private let identity: stat
    private init(location: URL, fd: Int32, identity: stat) { self.location = location; self.fd = fd; self.identity = identity }
    deinit { Darwin.close(fd) }
    static func acquire(_ args: [String]) throws -> (PublicationFixtureRoot, PublicationFixtureRequest) {
        guard args.count == 2, args[1].hasPrefix("/") else { throw PublicationFixtureFailure.invalidFixture }
        let location = URL(fileURLWithPath: args[1], isDirectory: true)
        let canonical = location.resolvingSymlinksInPath().standardizedFileURL.path
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard canonical == args[1], location.lastPathComponent.hasPrefix("koe-c2-publication-"),
              [temporary, "/private/tmp"].contains(where: { canonical.hasPrefix($0 + "/") }) else { throw PublicationFixtureFailure.invalidFixture }
        let fd = Darwin.open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PublicationFixtureFailure.invalidFixture }
        var accepted = false
        defer { if !accepted { Darwin.close(fd) } }
        var info = stat(), named = stat()
        guard fstat(fd, &info) == 0, lstat(canonical, &named) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700,
              named.st_mode & S_IFMT == S_IFDIR, info.st_dev == named.st_dev, info.st_ino == named.st_ino else { throw PublicationFixtureFailure.invalidFixture }
        let names = try FileManager.default.contentsOfDirectory(atPath: canonical)
        // Names are checked after decoding the bounded explicit mode below.
        guard try readFile(fd, PublicationBoundaryFixture.marker, limit: 128) == PublicationBoundaryFixture.markerBytes else { throw PublicationFixtureFailure.invalidFixture }
        let bytes = try readFile(fd, "request.json", limit: 4096)
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(object.keys) == Set(["version", "mode", "scenario"]) else { throw PublicationFixtureFailure.invalidFixture }
        let request = try JSONDecoder().decode(PublicationFixtureRequest.self, from: bytes)
        guard request.version == 1 else { throw PublicationFixtureFailure.invalidFixture }
        if args.first == "--c2-managed-publication-test-v1" && request.scenario.recovery {
            let allowed: Set<String> = [PublicationBoundaryFixture.marker,"request.json","library","producer.json","result.json","recovery-1.json","recovery-2.json","producer.stdout","producer.stderr","recover1.stdout","recover1.stderr","recover2.stdout","recover2.stderr"]
            guard Set(names).isSubset(of: allowed), Set(names).isSuperset(of: [PublicationBoundaryFixture.marker,"request.json","library","producer.json"]),
                  request.mode == .asyncCriticalSection else { throw PublicationFixtureFailure.invalidFixture }
        } else {
            guard Set(names) == Set([PublicationBoundaryFixture.marker,"request.json"]) else { throw PublicationFixtureFailure.invalidFixture }
        }
        let root = PublicationFixtureRoot(location: location, fd: fd, identity: info)
        accepted = true; return (root, request)
    }
    private static func readFile(_ parent: Int32, _ name: String, limit: Int) throws -> Data {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PublicationFixtureFailure.invalidFixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_uid == geteuid(),
              before.st_mode & 0o777 == 0o600, before.st_nlink == 1, before.st_size > 0, before.st_size <= Int64(limit) else { throw PublicationFixtureFailure.invalidFixture }
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == Int(before.st_size), fstat(fd, &after) == 0,
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_mode & S_IFMT == S_IFREG,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, after.st_dev == named.st_dev, after.st_ino == named.st_ino,
              after.st_uid == geteuid(), after.st_nlink == 1, after.st_mode & 0o777 == 0o600,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw PublicationFixtureFailure.invalidFixture }
        return bytes
    }
    func readProducer() throws -> Data { try Self.readFile(fd, "producer.json", limit: 4096) }
    func writeProducer(_ bytes: Data) throws {
        outputLock.lock(); defer { outputLock.unlock() }
        let temp = ".producer-next.json"
        let output = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw PublicationFixtureFailure.setup }
        let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        try file.write(contentsOf: bytes); try file.synchronize(); try file.close()
        guard renameat(fd, temp, fd, "producer.json") == 0, fsync(fd) == 0 else { throw PublicationFixtureFailure.setup }
    }
    func writeResult(_ bytes: Data, name: String = "result.json") throws {
        guard ["result.json","recovery-1.json","recovery-2.json"].contains(name) else { throw PublicationFixtureFailure.invalidFixture }
        outputLock.lock(); defer { outputLock.unlock() }
        var current = stat(), named = stat()
        guard fstat(fd, &current) == 0, lstat(location.path, &named) == 0,
              current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
              named.st_mode & S_IFMT == S_IFDIR, named.st_dev == identity.st_dev, named.st_ino == identity.st_ino else { throw PublicationFixtureFailure.invalidFixture }
        let output = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw PublicationFixtureFailure.invalidFixture }
        let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        try file.write(contentsOf: bytes); try file.synchronize(); try file.close()
        guard fsync(fd) == 0 else { throw PublicationFixtureFailure.setup }
    }
}

private final class PublicationLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { waiter in
            lock.lock()
            if open { lock.unlock(); waiter.resume() }
            else { waiters.append(waiter); lock.unlock() }
        }
    }
    func release() {
        lock.lock(); open = true; let all = waiters; waiters.removeAll(); lock.unlock()
        for waiter in all { waiter.resume() }
    }
}
private func publicationSeconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}
private struct PublicationInterval: Codable, Sendable {
    let phase: String
    let ordinal: Int
    let started: Double
    let ended: Double
    let synchronousBlockedSeconds: Double?
}
private struct PublicationResult: Codable, Sendable {
    let version: Int
    let libraryID: LibraryID
    let candidate: DownloadHandoffExperimentMode
    let scenario: PublicationScenario
    let outcome: String // observed != candidate acceptance
    let wallSeconds: Double
    let callbacks: [PublicationInterval]
    let adapterCalls: [PublicationInterval]
    let manualGateSeconds: Double?
    let gateLocation: String?
    let getterReturnedBeforeRelease: Bool?
    let cancelObservedBeforeRelease: Bool?
    let cancelReturnedBeforeRelease: Bool?
    let cancelReturned: Bool
    let sourceStarts: Int
    let nextSendAfterCancelRequest: Bool
    let nextSendAfterCancelObserved: Bool
    let cancelRequestedAt: Double?
    let cancelObservedAt: Double?
    let cancelReturnedAt: Double?
    let nextSendWhileFirstUnregistered: Bool
    let firstRegisteredAtCallback: Bool?
    let registeredAtEnd: Int
    let physicalCopies: Int
    let completeParts: Int
    let allObservedFilesIntact: Bool
    let heldRealDatabaseTransaction: Bool
    let failures: [String]
}
private final class PublicationTrace: @unchecked Sendable {
    let origin = ContinuousClock.now
    let ready = PublicationLatch(), callbackRelease = PublicationLatch(), done = PublicationLatch()
    let getterDone = PublicationLatch(), getterSubmitted = PublicationLatch()
    let cancelSubmitted = PublicationLatch(), cancelObserved = PublicationLatch()
    let storeReturned = PublicationLatch(), databaseReleased = PublicationLatch()
    private let lock = NSLock()
    private var callbacks: [PublicationInterval] = [], calls: [PublicationInterval] = []
    private var starts = 0, settled = 0
    private var getter = false, cancellationRequested = false, cancellationObserved = false, cancellationReturned = false
    private var getterBefore: Bool?, cancelObservedBefore: Bool?, cancelReturnedBefore: Bool?, manual: Double?, gateEntry: Double?
    private var nextAfterCancel = false, nextAfterObserved = false, nextWithoutRegistration = false, firstRegistered: Bool?, heldDatabase = false
    private var cancelRequestTime: Double?, cancelObservationTime: Double?, cancelReturnTime: Double?
    private var materials: [Int: DownloadPreparedPublication] = [:], problems: [String] = []
    func elapsed() -> Double { publicationSeconds(origin.duration(to: .now)) }
    func interval(_ phase: DownloadPublicationProbePhase, ordinal: Int, start: Double, blocked: Double?, adapter: Bool) {
        let value = PublicationInterval(phase: phase.rawValue, ordinal: ordinal, started: start, ended: elapsed(), synchronousBlockedSeconds: blocked)
        lock.lock(); if adapter { calls.append(value) } else { callbacks.append(value) }; lock.unlock()
    }
    func note(_ phase: DownloadPublicationProbePhase, context: DownloadPublicationProbeContext, cancellation: Bool) {
        lock.lock()
        if phase == .cancellationObserved { cancellationObserved = true; if cancelObservationTime == nil { cancelObservationTime = elapsed() } }
        if let prepared = context.prepared { materials[context.request.entry.originalName.hasSuffix("-1") ? 1 : 2] = prepared }
        if phase == .queueSettled { settled += 1 }
        let finished = phase == .queueSettled && settled >= (cancellation ? 1 : 2)
        lock.unlock()
        if phase == .cancellationObserved { cancelObserved.release() }
        if finished { done.release() }
    }
    func startCount() -> Int { lock.lock(); defer { lock.unlock() }; return starts }
    func databaseWasHeld() -> Bool { lock.lock(); defer { lock.unlock() }; return heldDatabase }
    func began() {
        lock.lock(); starts += 1
        if starts > 1 { nextAfterCancel = nextAfterCancel || cancellationRequested; nextAfterObserved = nextAfterObserved || cancellationObserved; nextWithoutRegistration = nextWithoutRegistration || firstRegistered != true }
        lock.unlock()
    }
    func submittedGetter() { getterSubmitted.release() }
    func returnedGetter() { lock.lock(); getter = true; lock.unlock(); getterDone.release() }
    func submittedCancel() { lock.lock(); cancellationRequested = true; cancelRequestTime = elapsed(); lock.unlock(); cancelSubmitted.release() }
    func returnedCancel() { lock.lock(); cancellationReturned = true; cancelReturnTime = elapsed(); lock.unlock() }
    func beginGate() { lock.lock(); gateEntry = elapsed(); lock.unlock(); ready.release() }
    func problem(_ value: String) { lock.lock(); problems.append(value); lock.unlock() }
    func beforeRelease(gateStart: Double, getterScenario: Bool, cancellationScenario: Bool) {
        lock.lock()
        if getterScenario { getterBefore = getter }
        if cancellationScenario { cancelObservedBefore = cancellationObserved; cancelReturnedBefore = cancellationReturned }
        manual = elapsed() - (gateEntry ?? gateStart); lock.unlock()
    }
    func held() { lock.lock(); heldDatabase = true; lock.unlock() }
    func adapterResult(_ observation: DownloadRegistrationAdapterObservation?, first: Bool) {
        lock.lock()
        if first { firstRegistered = observation?.resolution?.state == .registered }
        if let issue = observation?.issue, !problems.contains(issue.rawValue) { problems.append(issue.rawValue) }
        if observation?.resolution?.state == .savedPendingRegistration { problems.append("savedPendingRegistration") }
        lock.unlock()
    }
    func result(libraryID: LibraryID, request: PublicationFixtureRequest, bytes: Data, registered: Int) -> PublicationResult {
        lock.lock()
        let captured = materials, count = starts, nextCancel = nextAfterCancel, nextObserved = nextAfterObserved, nextRegistration = nextWithoutRegistration,
            returned = cancellationReturned, seenGetter = getterBefore, seenCancel = cancelObservedBefore,
            returnedBefore = cancelReturnedBefore, gate = manual, registeredFirst = firstRegistered,
            database = heldDatabase, recordedProblems = problems, callbackIntervals = callbacks, adapterIntervals = calls,
            cancelRequestAt = cancelRequestTime, cancelObservationAt = cancelObservationTime, cancelReturnAt = cancelReturnTime
        lock.unlock()
        var copies = 0, parts = 0, intact = true
        for material in captured.values {
            let part = try? Data(contentsOf: material.partialLocation), target = try? Data(contentsOf: material.destination)
            if part != nil { parts += 1; intact = intact && part == bytes }
            if target != nil { copies += 1; intact = intact && target == bytes }
            if part == nil && target == nil { intact = false }
        }
        var failures = recordedProblems
        if !intact { failures.append("filePreservationFailed") }
        if nextObserved { failures.append("nextSendAfterCancelObserved") }
        if nextRegistration { failures.append("nextSendWhileFirstUnregistered") }
        if request.scenario == .heldDatabase && database && registeredFirst == true { failures.append("unexpectedWriteDuringHeldContender") }
        let outcome = failures.contains("databaseHoldSetupFailed") ? "setupFailure" : (failures.isEmpty ? "observed" : (request.scenario == .heldDatabase ? "refused" : "candidateFailure"))
        let gateLocation: String?
        switch request.scenario {
        case .ordinary: gateLocation = nil
        case .getterReentry, .cancelReceipt: gateLocation = "afterReceiptWriteBeforeCallbackReturn"
        case .cancelRegistration: gateLocation = "beforeRegistrationCall"
        case .heldDatabase: gateLocation = "aroundRegistrationCallWithRawContender"
        default: gateLocation = nil
        }
        return .init(version: 1, libraryID: libraryID, candidate: request.mode, scenario: request.scenario, outcome: outcome,
            wallSeconds: elapsed(), callbacks: callbackIntervals, adapterCalls: adapterIntervals, manualGateSeconds: gate, gateLocation: gateLocation,
            getterReturnedBeforeRelease: seenGetter, cancelObservedBeforeRelease: seenCancel, cancelReturnedBeforeRelease: returnedBefore,
            cancelReturned: returned, sourceStarts: count, nextSendAfterCancelRequest: nextCancel,
            nextSendAfterCancelObserved: nextObserved, cancelRequestedAt: cancelRequestAt, cancelObservedAt: cancelObservationAt, cancelReturnedAt: cancelReturnAt,
            nextSendWhileFirstUnregistered: nextRegistration, firstRegisteredAtCallback: registeredFirst, registeredAtEnd: registered,
            physicalCopies: copies, completeParts: parts, allObservedFilesIntact: intact, heldRealDatabaseTransaction: database, failures: failures)
    }
}

// Deliberate raw contender on the SAME fresh fixture SQLite file. Not a second
// Store or a substitute registration backend; it only holds BEGIN IMMEDIATE.
private final class PublicationDatabaseHold: @unchecked Sendable {
    private let lock = NSLock()
    private var database: OpaquePointer?
    func begin(_ location: URL) throws {
        lock.lock(); defer { lock.unlock() }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(location.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let opened else { if let opened { sqlite3_close(opened) }; throw PublicationFixtureFailure.setup }
        guard sqlite3_exec(opened, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { sqlite3_close(opened); throw PublicationFixtureFailure.setup }
        database = opened
    }
    func release() {
        lock.lock(); defer { lock.unlock() }
        if let database { sqlite3_exec(database, "ROLLBACK", nil, nil, nil); sqlite3_close(database); self.database = nil }
    }
    deinit { release() }
}
private struct PublicationListingWire: ListingAdapter {
    let entries: [RecordingEntry]
    func independentCount(_ request: ListingRequest) -> ListingCountReply { .init(request: request, count: entries.count) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        let text: String = request.range.map { index -> String in
            let value = entries[index - 1]; return "\(index),\(value.originalName),\(value.recordedTime),\(value.byteCount);"
        }.joined()
        return .init(request: request, notifications: [try Frame(command: 0x0043, body: Data(text.utf8)).encoded()])
    }
}
private actor PublicationSource: DownloadSource {
    let wire: Data, trace: PublicationTrace
    init(bytes: Data, trace: PublicationTrace) throws {
        self.trace = trace
        func u32(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }) }
        let count = UInt32(bytes.count)
        wire = try Frame(command: 0x0245, body: u32(count)).encoded()
            + Frame(command: 0x0345, body: u32(count) + bytes).encoded() + Frame(command: 0x0445, body: u32(count)).encoded()
    }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) -> DownloadTransferStart {
        trace.began()
        let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        pair.continuation.yield(.bytes(attempt: attempt, wire)); pair.continuation.yield(.windowEnded(attempt: attempt)); pair.continuation.finish()
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) {}
}
private final class PublicationQueueReference: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: DownloadQueue?
    func set(_ value: DownloadQueue?) { lock.lock(); queue = value; lock.unlock() }
    func get() -> DownloadQueue? { lock.lock(); defer { lock.unlock() }; return queue }
}
private actor PublicationWork {
    let adapters: [DownloadRegistrationAdapter], trace: PublicationTrace, scenario: PublicationScenario
    let queueReference: PublicationQueueReference
    init(adapters: [DownloadRegistrationAdapter], trace: PublicationTrace, scenario: PublicationScenario, queueReference: PublicationQueueReference) {
        self.adapters = adapters; self.trace = trace; self.scenario = scenario; self.queueReference = queueReference
    }
    func handle(_ phase: DownloadPublicationProbePhase, _ context: DownloadPublicationProbeContext) async {
        let ordinal = context.request.entry.originalName.hasSuffix("-1") ? 1 : 2
        let first = ordinal == 1
        if first && phase == .beforeResult && (scenario == .cancelRegistration || scenario == .heldDatabase) {
            trace.beginGate(); await trace.callbackRelease.wait()
        }
        let start = trace.elapsed()
        await adapters[ordinal - 1].observe(phase, context)
        trace.interval(phase, ordinal: ordinal, start: start, blocked: nil, adapter: true)
        trace.adapterResult(await adapters[ordinal - 1].observation(for: context.attemptID), first: first && phase == .beforeResult)
        if first && phase == .prepared && scenario == .getterReentry {
            // Actual callback -> Queue getter dependency. Sync mode still owns
            // Queue's actor while waiting for this work: a real cycle, isolated
            // to the child and never accepted by a watchdog as a passing test.
            trace.submittedGetter()
            FileHandle.standardOutput.write(Data("C2_REENTRY_SUBMITTED\n".utf8))
            if let queue = queueReference.get() { _ = await queue.snapshot(); trace.returnedGetter() }
            else { trace.problem("queueReferenceUnavailable") }
            trace.beginGate(); await trace.callbackRelease.wait()
        } else if first && phase == .prepared && scenario == .cancelReceipt {
            trace.beginGate(); await trace.callbackRelease.wait()
        }
        if first && phase == .beforeResult && scenario == .heldDatabase {
            trace.storeReturned.release(); await trace.databaseReleased.wait()
        }
    }
}
private enum PublicationExperiment {
    static func run(root: URL, request: PublicationFixtureRequest) async throws -> PublicationResult {
        let libraryRoot = try ManagedLibraryRoot(location: root.appendingPathComponent("library"), libraryID: LibraryID())
        let library = try await KoeLibrary.open(.createNew(libraryRoot))
        let bytes = try DownloadSyntheticOgg.exactSize(73)
        let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-C1-PUBLICATION-EXPERIMENT"),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-publication-\($0)", recordedTime: "20260101000000", byteCount: UInt64(bytes.count)) }
        let sessions = SessionStub(context: session), lists = RecordingListing(sessions: sessions, adapter: PublicationListingWire(entries: entries))
        let view = try await lists.refresh(); guard view.isDownloadReady else { await library.close(); throw PublicationFixtureFailure.setup }
        let choices = [try await lists.prepareSelection(entries[0]), try await lists.prepareSelection(entries[1])]
        let batch = BatchID(), trace = PublicationTrace()
        let adapters = choices.map { DownloadRegistrationAdapter(library: library, selection: $0, sessions: sessions, lists: lists, batchID: batch) }
        let queueReference = PublicationQueueReference()
        let work = PublicationWork(adapters: adapters, trace: trace, scenario: request.scenario, queueReference: queueReference)
        let isWork: @Sendable (DownloadPublicationProbePhase) -> Bool = { [.beforeRequest, .prepared, .beforeResult].contains($0) }
        let sync: @Sendable (DownloadPublicationProbePhase, DownloadPublicationProbeContext) -> Void = { phase, context in
            trace.note(phase, context: context, cancellation: request.scenario.cancellation)
            guard request.mode == .synchronousThreadBridge, isWork(phase) else { return }
            let start = trace.elapsed(), completed = DispatchSemaphore(value: 0)
            Task.detached { await work.handle(phase, context); completed.signal() }
            // Only the CHILD experiment blocks a host thread. Parent watchdog
            // classifies a hang; no deadline is converted into a passing result.
            let blockedStart = trace.elapsed()
            completed.wait()
            let blocked = trace.elapsed() - blockedStart
            trace.interval(phase, ordinal: context.request.entry.originalName.hasSuffix("-1") ? 1 : 2,
                           start: start, blocked: blocked, adapter: false)
        }
        let asynchronous: @Sendable (DownloadPublicationProbePhase, DownloadPublicationProbeContext) async -> Void = { phase, context in
            guard request.mode == .asyncCriticalSection, isWork(phase) else { return }
            let start = trace.elapsed(); await work.handle(phase, context)
            trace.interval(phase, ordinal: context.request.entry.originalName.hasSuffix("-1") ? 1 : 2, start: start, blocked: nil, adapter: false)
        }
        let probe = DownloadPublicationProbe(synchronous: sync,
            asynchronous: request.mode == .asyncCriticalSection ? asynchronous : nil, experiment: request.mode)
        let queue = DownloadQueue(source: try PublicationSource(bytes: bytes, trace: trace),
            directory: try DownloadDirectory(root: LibraryLayout(root: libraryRoot).audioDirectory), publicationProbe: probe)
        queueReference.set(queue)
        let databaseHold = PublicationDatabaseHold()
        let controller = Task {
            guard request.scenario != .ordinary else { return }
            await trace.ready.wait(); let gateStart = trace.elapsed()
            if request.scenario == .getterReentry {
                // Ready is emitted only AFTER the callback's real snapshot
                // returned. Sync reentry cannot reach this point; its parent
                // watchdog records an uncompleted experiment, never PASS.
                await trace.getterDone.wait()
                trace.beforeRelease(gateStart: gateStart, getterScenario: true, cancellationScenario: false)
                trace.callbackRelease.release()
            } else if request.scenario.cancellation {
                let cancellation = Task { trace.submittedCancel(); await queue.cancelRemaining(); trace.returnedCancel() }
                await trace.cancelSubmitted.wait()
                if request.mode == .asyncCriticalSection { await trace.cancelObserved.wait(); _ = await queue.snapshot() }
                trace.beforeRelease(gateStart: gateStart, getterScenario: false, cancellationScenario: true)
                trace.callbackRelease.release(); await cancellation.value
            } else {
                do { try databaseHold.begin(LibraryLayout(root: libraryRoot).databaseLocation); trace.held() }
                catch { trace.problem("databaseHoldSetupFailed"); trace.callbackRelease.release(); trace.databaseReleased.release(); return }
                trace.callbackRelease.release(); await trace.storeReturned.wait()
                databaseHold.release(); trace.databaseReleased.release()
            }
        }
        do {
            for choice in choices { _ = try await queue.enqueue(.init(session: choice.session, entry: choice.entry, candidate: choice.candidate, forceDownload: choice.forceDownload)) }
            try await queue.start(); await trace.done.wait(); await controller.value
            await queue.shutdown(); queueReference.set(nil)
            var registered = 0
            for entry in entries {
                registered += try await library.candidates(matching: .init(id: SourceID(), verifiedSerial: "SYNTHETIC-C1-PUBLICATION-EXPERIMENT",
                    originalName: entry.originalName, recordedTime: entry.recordedTime, byteCount: entry.byteCount)).count
            }
            let result = trace.result(libraryID: libraryRoot.libraryID, request: request, bytes: bytes, registered: registered)
            await library.close(); return result
        } catch {
            trace.ready.release(); trace.callbackRelease.release(); trace.databaseReleased.release(); databaseHold.release()
            trace.getterSubmitted.release(); trace.getterDone.release(); trace.cancelSubmitted.release(); trace.cancelObserved.release(); trace.storeReturned.release()
            controller.cancel(); await queue.shutdown(); await controller.value; queueReference.set(nil); await library.close(); throw error
        }
    }
}
#endif

#if os(macOS)
private struct ManagedProducerInfo: Codable, Sendable {
    let version: Int
    let libraryID: LibraryID
    let reuse: Bool
    var operationID: UUID?
    var successfulPublicationSyncs = 0
}
private final class ManagedProducerObserver: @unchecked Sendable {
    private let lock = NSLock()
    private let root: PublicationFixtureRoot
    private let target: ManagedPublicationBoundary?
    private var info: ManagedProducerInfo
    private var held = false
    init(root: PublicationFixtureRoot, info: ManagedProducerInfo, target: ManagedPublicationBoundary?) throws {
        self.root = root; self.info = info; self.target = target
        try root.writeProducer(JSONEncoder().encode(info))
    }
    func syncCount() -> Int { lock.lock(); defer { lock.unlock() }; return info.successfulPublicationSyncs }
    func observe(_ boundary: ManagedPublicationBoundary, _ operation: UUID) {
        lock.lock()
        if info.operationID == nil { info.operationID = operation }
        if boundary == .directorySynced { info.successfulPublicationSyncs += 1 }
        let selected = info.operationID == operation && boundary == target && !held
        if selected { held = true }
        let snapshot = info
        lock.unlock()
        do { try root.writeProducer(JSONEncoder().encode(snapshot)) }
        catch { FileHandle.standardError.write(Data("C2_MANAGED_OBSERVER_FAILED\n".utf8)); exit(1) }
        if selected {
            FileHandle.standardOutput.write(Data("C2_MANAGED_READY \(boundary.rawValue)\n".utf8))
            // Real boundary, owned CHILD only. Parent records READY then SIGKILLs
            // this exact PID; no invented after-return transaction checkpoint.
            _ = try? FileHandle.standardInput.read(upToCount: 1)
        }
    }
}
private struct ManagedOperationFact: Codable {
    let operationID: UUID
    let attemptID: UUID
    let state: String
    let recordingID: UUID?
    let copyID: UUID?
}
private struct ManagedFixtureResult: Codable {
    let version: Int
    let libraryID: LibraryID
    let status: String
    let sourceStarts: Int
    let registeredRecords: Int
    let registeredCopies: Int
    let completeFiles: Int
    let uniqueCompleteInodes: Int
    let allBytesMatch: Bool
    let titlePreserved: Bool
    let successfulPublicationSyncs: Int
    let operations: [ManagedOperationFact]
}
private enum ManagedPublicationFixture {
    static func run(_ args: [String]) async -> Int32 {
        let acquired: (PublicationFixtureRoot, PublicationFixtureRequest)
        do {
            acquired = try PublicationFixtureRoot.acquire(args)
            guard acquired.1.mode == .asyncCriticalSection, acquired.1.scenario != .getterReentry else { throw PublicationFixtureFailure.invalidFixture }
        } catch { FileHandle.standardError.write(Data("C2_PUBLICATION_REFUSED\n".utf8)); return 78 }
        let (root, request) = acquired
        do {
            let result: ManagedFixtureResult
            if request.scenario.recovery { result = try await recover(root) }
            else { result = try await produce(root, request) }
            try root.writeResult(JSONEncoder().encode(result), name: request.scenario == .recover1 ? "recovery-1.json" : (request.scenario == .recover2 ? "recovery-2.json" : "result.json"))
            print("C2_MANAGED status=\(result.status)")
            return 0 // status pending is NOT registered/success.
        } catch { FileHandle.standardError.write(Data("C2_MANAGED_FAILED\n".utf8)); return 1 }
    }
    private static func entries() -> [RecordingEntry] {
        (1...2).map { .init(index: String($0), originalName: "synthetic-publication-\($0)", recordedTime: "20260101000000", byteCount: 73) }
    }
    private static let serial = "SYNTHETIC-C1-PUBLICATION-EXPERIMENT"
    private static func produce(_ root: PublicationFixtureRoot, _ request: PublicationFixtureRequest) async throws -> ManagedFixtureResult {
        let reference = try ManagedLibraryRoot(location: root.location.appendingPathComponent("library"), libraryID: LibraryID())
        let library = try await KoeLibrary.open(.createNew(reference))
        let bytes = try DownloadSyntheticOgg.exactSize(73), session = SessionContext(generation: UUID(), identity: .verifiedSerial(serial),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let sessions = SessionStub(context: session), records = entries(), trace = PublicationTrace()
        let reused = request.scenario == .crashReuseBeforeDiscard
        var inventory: [CandidateCopy] = []
        if reused {
            // Actual P1 Queue/FileStore seed; never manually place an alleged
            // producer crash file. Register its real complete bytes with a title.
            let source = try PublicationSource(bytes: bytes, trace: PublicationTrace())
            let seed = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: reference).audioDirectory))
            let selected = DownloadRequest(session: session, entry: records[0], candidate: .none)
            let id = try await seed.enqueue(selected), stream = await seed.events(for: id)
            try await seed.start()
            var saved: LocalCopy?
            for try await event in stream { if case .finished(let report) = event, case .saved(let copy) = report.download { saved = copy } }
            await seed.shutdown()
            guard let saved else { await library.close(); throw PublicationFixtureFailure.setup }
            let copy = LibraryCopy(id: CopyID(), relativePath: try ManagedRelativePath("audio/" + saved.location.lastPathComponent), byteCount: saved.byteCount, sha256: saved.contentDigest, evidence: .p1StrictOgg)
            _ = try await library.registerCompleteCopy(.init(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
                source: .init(id: SourceID(), verifiedSerial: serial, originalName: records[0].originalName, recordedTime: records[0].recordedTime, byteCount: 73),
                copy: copy, title: "synthetic-preserved-title"))
            inventory = [.init(sourceIdentity: session.identity, location: saved.location, entry: records[0], state: .verified, contentDigest: saved.contentDigest)]
        }
        let listing = RecordingListing(sessions: sessions, adapter: PublicationListingWire(entries: records), inventory: SuppliedCandidateInventory(inventory))
        _ = try await listing.refresh()
        var choices = [try await listing.prepareSelection(records[0], forceDownload: reused)]
        if request.scenario.boundary == nil { choices.append(try await listing.prepareSelection(records[1])) }
        let observer = try ManagedProducerObserver(root: root, info: .init(version: 1, libraryID: reference.libraryID, reuse: reused, operationID: nil), target: request.scenario.boundary)
        let policy = DownloadRegistrationPolicy(library: library, selections: choices, sessions: sessions, lists: listing,
            observer: { stage, operation in observer.observe(stage, operation) })
        let done = PublicationLatch(), preparedGate = PublicationLatch(), releaseGate = PublicationLatch(), registrationGate = PublicationLatch(), afterStore = PublicationLatch()
        let probe = DownloadPublicationProbe(synchronous: { phase, context in trace.note(phase, context: context, cancellation: request.scenario.cancellation) }, asynchronous: { phase, context in
            let first = context.request.entry.originalName.hasSuffix("-1")
            if first && phase == .prepared && request.scenario == .cancelReceipt { preparedGate.release(); await releaseGate.wait() }
            if first && phase == .beforeResult && (request.scenario == .cancelRegistration || request.scenario == .heldDatabase) { registrationGate.release(); await releaseGate.wait() }
            if first && phase == .afterResult && request.scenario == .heldDatabase { afterStore.release() }
            if phase == .queueSettled {
                if context.report?.registration?.permitsContinuation == false || request.scenario.cancellation || context.request.entry.originalName.hasSuffix("-2") { done.release() }
                if request.scenario.boundary != nil { done.release() }
            }
        })
        let queue = DownloadQueue(source: try PublicationSource(bytes: bytes, trace: trace), directory: try DownloadDirectory(root: LibraryLayout(root: reference).audioDirectory), publicationProbe: probe, managedPolicy: policy)
        let hold = PublicationDatabaseHold()
        let controller = Task {
            if request.scenario == .cancelReceipt || request.scenario == .cancelRegistration {
                if request.scenario == .cancelReceipt { await preparedGate.wait() } else { await registrationGate.wait() }
                let cancellation = Task { await queue.cancelRemaining() }
                await trace.cancelObserved.wait(); _ = await queue.snapshot()
                releaseGate.release(); await cancellation.value
            } else if request.scenario == .heldDatabase {
                await registrationGate.wait()
                do { try hold.begin(LibraryLayout(root: reference).databaseLocation); trace.held() }
                catch { trace.problem("databaseHoldSetupFailed"); releaseGate.release(); return }
                releaseGate.release(); await afterStore.wait(); hold.release()
            }
        }
        do {
            for choice in choices { _ = try await queue.enqueue(.init(session: choice.session, entry: choice.entry, candidate: choice.candidate, forceDownload: choice.forceDownload)) }
            try await queue.start(); await done.wait(); await controller.value; await queue.shutdown()
            // No local retry/reconcile here: a failed registration must remain
            // paused in the report, not be silently turned into final success.
            if request.scenario == .heldDatabase && !trace.databaseWasHeld() { throw PublicationFixtureFailure.setup }
            let snapshots = await queue.snapshot(), observed = try await facts(library: library, reference: reference, bytes: bytes, reuse: reused)
            let pending = snapshots.items.contains { item in item.state == .failed }
            var registrationPending = false
            for item in snapshots.items where item.state == .saved {
                if await queue.managedRegistration(for: item.id)?.permitsContinuation != true { registrationPending = true }
            }
            await library.close()
            let status = pending || registrationPending ? "pending" : (snapshots.items.contains { $0.state == .cancelled } ? "cancelled" : "registered")
            return .init(version: 1, libraryID: reference.libraryID, status: status, sourceStarts: trace.startCount(),
                registeredRecords: observed.records, registeredCopies: observed.copies, completeFiles: observed.files, uniqueCompleteInodes: observed.inodes,
                allBytesMatch: observed.bytes, titlePreserved: observed.title, successfulPublicationSyncs: observer.syncCount(), operations: [])
        } catch { releaseGate.release(); preparedGate.release(); registrationGate.release(); afterStore.release(); hold.release(); controller.cancel(); await queue.shutdown(); await library.close(); throw error }
    }
    private struct Facts { let records: Int; let copies: Int; let files: Int; let inodes: Int; let bytes: Bool; let title: Bool }
    private static func facts(library: KoeLibrary, reference: ManagedLibraryRoot, bytes: Data, reuse: Bool) async throws -> Facts {
        var recordingIDs = Set<RecordingID>(), copyIDs = Set<CopyID>(), title = true
        for entry in entries() {
            let candidates = try await library.candidates(matching: .init(id: SourceID(), verifiedSerial: serial, originalName: entry.originalName, recordedTime: entry.recordedTime, byteCount: 73))
            for candidate in candidates {
                recordingIDs.insert(candidate.recordingID); copyIDs.insert(candidate.copy.id)
                if reuse {
                    let value = try await library.recording(candidate.recordingID)
                    title = title && value?.registration.title == "synthetic-preserved-title"
                }
            }
        }
        let path = LibraryLayout(root: reference).audioDirectory, fd = Darwin.open(path.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PublicationFixtureFailure.setup }; defer { Darwin.close(fd) }
        let names = try FileManager.default.contentsOfDirectory(atPath: path.path)
        var nodes = Set<String>(), valid = true, files = 0
        for name in names {
            let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard input >= 0 else { valid = false; continue }
            let file = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            var info = stat()
            if fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 73 {
                let actual = try file.read(upToCount: 74) ?? Data()
                valid = valid && actual == bytes; files += 1; nodes.insert("\(info.st_dev):\(info.st_ino)")
            } else { valid = false }
            try? file.close()
        }
        return .init(records: recordingIDs.count, copies: copyIDs.count, files: files, inodes: nodes.count, bytes: valid, title: title)
    }
    private static func recover(_ root: PublicationFixtureRoot) async throws -> ManagedFixtureResult {
        let info = try JSONDecoder().decode(ManagedProducerInfo.self, from: root.readProducer())
        guard info.version == 1 else { throw PublicationFixtureFailure.invalidFixture }
        let reference = try ManagedLibraryRoot(location: root.location.appendingPathComponent("library"), libraryID: info.libraryID)
        let library = try await KoeLibrary.open(.openExisting(reference))
        do {
            let values = try await DownloadRegistrationHandoff(library: library).reconcile()
            let raw = try await facts(library: library, reference: reference, bytes: DownloadSyntheticOgg.exactSize(73), reuse: info.reuse)
            await library.close()
            return .init(version: 1, libraryID: info.libraryID, status: "reconciled", sourceStarts: 0, registeredRecords: raw.records, registeredCopies: raw.copies,
                completeFiles: raw.files, uniqueCompleteInodes: raw.inodes, allBytesMatch: raw.bytes, titlePreserved: raw.title, successfulPublicationSyncs: info.successfulPublicationSyncs,
                operations: values.map { .init(operationID: $0.operationID.rawValue, attemptID: $0.attemptID.rawValue, state: $0.state.rawValue,
                    recordingID: $0.registered?.registration.recordingID.rawValue, copyID: $0.registered?.registration.copy.id.rawValue) })
        } catch { await library.close(); throw error }
    }
}
#endif
