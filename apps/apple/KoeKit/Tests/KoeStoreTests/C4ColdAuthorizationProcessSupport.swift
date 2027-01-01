#if os(macOS)
import Foundation
import Dispatch
import Darwin
import KoeDownload
import KoeSession
@testable import KoeStore

struct C4ColdProcessRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case retry, noGrant, failedLiveVerification, persistentRetry, reconciledRetry }
    let schema: Int
    let action: Action
    let root: ManagedLibraryRoot
    let batch: BatchID
    let stable: ItemID
    let previous: AttemptID
    let reply: String
}
struct C4ColdProcessReply: Codable, Sendable {
    let pid: Int32
    let issue: StoreIssue?
    let saved: Bool
    let registered: Bool
    let initialBytes: [UInt64]
    let sourceBegins: Int
    let history: C4ProcessHistory?
}
private enum C4ColdChildFailure: Error { case setup, deadline }

private actor C4ColdFreshSource: DownloadSource {
    let root: ManagedLibraryRoot
    let batch: BatchID
    let stable: ItemID
    let listing: C4ProcessListing
    let selected: ListingSelection
    let store: TaskJournalStore
    let log: URL
    private var bytesAtBegin: [UInt64] = []
    init(_ request: C4ColdProcessRequest, listing: C4ProcessListing, store: TaskJournalStore, log: URL) {
        root = request.root; batch = request.batch; stable = request.stable
        self.listing = listing; selected = listing.choices[1]; self.store = store; self.log = log
    }
    private func append(_ line: String) throws {
        let fd = open(log.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw C4ColdChildFailure.setup }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: Data((line + "\n").utf8)); try file.synchronize()
    }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification {
        try append("cold-verify " + request.entry.originalName)
        return await DownloadSelectionVerifier(sessions: listing.sessions, lists: listing.listing, baseline: selected.userSnapshot).check(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        guard let item = try await store.history(for: batch)?.items.first(where: { $0.id == stable }),
              item.currentAttemptID?.rawValue == attempt,
              let last = item.attempts.last?.checkpoints.last else { throw C4ColdChildFailure.setup }
        bytesAtBegin.append(last.effectiveBytes)
        try append("cold-begin " + request.entry.originalName)
        let stream = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        for wire in try c4ProcessWire(c4ProcessPayload(1)) { stream.continuation.yield(.bytes(attempt: attempt, wire)) }
        stream.continuation.yield(.windowEnded(attempt: attempt)); stream.continuation.finish()
        return .init(outcome: .sent, input: stream.stream)
    }
    func end(attempt: UUID) {}
    func initial() -> [UInt64] { bytesAtBegin }
}

// Same marked private fixture protocol, SAME compiled test binary. A child
// selects only this suite and exits from the first statement's handler.
enum C4ColdProcessDriver {
    private static let variable = "KOE_C4_COLD_AUTH_REQUEST"
    private static let worker = DispatchQueue(label: "koe.c4.cold-child")
    private static let poison = C4ColdSpawnBudget()
    static func run(_ request: C4ColdProcessRequest, fixture: C4ProcessFixture) async throws -> C4ColdProcessReply {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do { continuation.resume(returning: try runBlocking(request, fixture: fixture)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    private static func read(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw C4ColdChildFailure.setup }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= Int64(limit) else { throw C4ColdChildFailure.setup }
        let value = try file.read(upToCount: limit + 1) ?? Data()
        guard value.count == Int(info.st_size) else { throw C4ColdChildFailure.setup }; return value
    }
    private static func write(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw C4ColdChildFailure.setup }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
        try file.write(contentsOf: data); try file.synchronize()
    }
    private static func runBlocking(_ request: C4ColdProcessRequest, fixture: C4ProcessFixture) throws -> C4ColdProcessReply {
        try poison.check()
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--test-bundle-path"), args.indices.contains(index + 1) else { throw C4ColdChildFailure.setup }
        let input = fixture.sandbox.appendingPathComponent("cold-request-" + UUID().uuidString + ".json")
        try write(JSONEncoder().encode(request), to: input)
        let process = Process(), ended = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = ["--test-bundle-path", args[index + 1], "--filter", "C4ColdAuthorizationProcessTests", args[index + 1], "--testing-library", "swift-testing"]
        var environment = [variable: input.path, "SWIFT_BACKTRACE": "enable=no"]
        for name in ["TMPDIR", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "__XCODE_BUILT_PRODUCTS_DIR_PATHS"] {
            if let value = ProcessInfo.processInfo.environment[name] { environment[name] = value }
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in ended.signal() }
        try process.run()
        if ended.wait(timeout: .now() + 30) != .success {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            if ended.wait(timeout: .now() + 5) != .success { poison.fail() }
            throw C4ColdChildFailure.deadline
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw C4ColdChildFailure.setup }
        let result = try JSONDecoder().decode(C4ColdProcessReply.self, from: read(fixture.sandbox.appendingPathComponent(request.reply), limit: 1_048_576))
        guard result.pid == process.processIdentifier else { throw C4ColdChildFailure.setup }; return result
    }
    static func performIfRequested() async {
        guard let value = ProcessInfo.processInfo.environment[variable] else { return }
        alarm(40)
        do {
            let input = URL(fileURLWithPath: value), sandbox = input.deletingLastPathComponent()
            let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            var info = stat()
            guard sandbox.deletingLastPathComponent().path == temporary.path,
                  sandbox.lastPathComponent.hasPrefix(C4ProcessFixture.prefix),
                  lstat(sandbox.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                  try read(sandbox.appendingPathComponent(C4ProcessFixture.markerName), limit: 128) == Data(C4ProcessFixture.markerText.utf8) else { _exit(64) }
            let request = try JSONDecoder().decode(C4ColdProcessRequest.self, from: read(input, limit: 65_536))
            guard request.schema == 1, request.root.location.standardizedFileURL.path == sandbox.appendingPathComponent("library").path,
                  request.reply.hasPrefix("cold-reply-"), request.reply.hasSuffix(".json"), !request.reply.contains("/") else { _exit(64) }
            let result = try await execute(request, sandbox: sandbox)
            let output = try JSONEncoder().encode(result)
            guard output.count <= 1_048_576 else { _exit(64) }
            try write(output, to: sandbox.appendingPathComponent(request.reply)); _exit(0)
        } catch { _exit(70) }
    }
    private static func execute(_ request: C4ColdProcessRequest, sandbox: URL) async throws -> C4ColdProcessReply {
        let library = try await KoeLibrary.open(.openExisting(request.root))
        let store = TaskJournalStore(library: library)
        if request.action == .noGrant {
            // Startup/history is truly read-only: no listing, session or Queue
            // is restored or even constructed without a new explicit request.
            let history = try await store.history(for: request.batch).map { C4ProcessHistory($0) }
            await library.close()
            return .init(pid: getpid(), issue: nil, saved: false, registered: false,
                         initialBytes: [], sourceBegins: 0, history: history)
        }
        // The specified startup order: local reconciliation, then a user retry.
        if request.action == .reconciledRetry { _ = try await DownloadRegistrationHandoff(library: library).reconcile() }
        let listing: C4ProcessListing // genuinely new full user view/session
        if request.action == .persistentRetry || request.action == .reconciledRetry {
            do {
                listing = try await C4ProcessListing.make(inventory: c4RetryInventory(library: library, batch: request.batch,
                    item: request.stable, replacing: request.previous))
            } catch ListingFailure.inventoryFailure {
                // An actual selection refusal is an observable reply, not a setup error.
                let history = try await store.history(for: request.batch).map { C4ProcessHistory($0) }
                await library.close()
                return .init(pid: getpid(), issue: .operationConflict, saved: false, registered: false,
                             initialBytes: [], sourceBegins: 0, history: history)
            }
        } else { listing = try await C4ProcessListing.make() }
        let fresh = listing.choices[1]
        let journal = TaskJournalDownloadJournal(store: store, batchID: request.batch)
        let source = C4ColdFreshSource(request, listing: listing, store: store, log: sandbox.appendingPathComponent(C4ProcessFixture.trafficName))
        let policy = DownloadRegistrationPolicy(library: library, selection: fresh, sessions: listing.sessions, lists: listing.listing, batchID: request.batch, mode: .manualRetry)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: request.root.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let runtime = try await queue.enqueue(.init(session: fresh.session, entry: fresh.entry, candidate: fresh.candidate, forceDownload: fresh.forceDownload))
        guard let queued = await queue.snapshot().items.first else { throw C4ColdChildFailure.setup }
        let approval = try TaskJournalQueueApproval(queued: queued, selection: fresh, stableItemID: request.stable, mode: .manualRetry)
        var issue: StoreIssue?, report: DownloadReport?
        if request.action != .noGrant {
            do { try await journal.authorizeColdRetry(approval: approval, replacing: request.previous) }
            catch { issue = error as? StoreIssue ?? .storageUnavailable }
        }
        if issue == nil {
            if request.action == .failedLiveVerification { await listing.sessions.traffic.disconnect() }
            let stream = await queue.events(for: runtime)
            try await queue.start(); report = try await c4DurableFinished(stream)
        }
        let initial = await source.initial()
        await queue.shutdown()
        let history = try await store.history(for: request.batch).map { C4ProcessHistory($0) }
        await library.close()
        let saved: Bool
        if let report, case .saved = report.download { saved = true } else { saved = false }
        return .init(pid: getpid(), issue: issue, saved: saved, registered: report?.registration?.state == .registered,
                     initialBytes: initial, sourceBegins: initial.count, history: history)
    }
}
private final class C4ColdSpawnBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false
    func check() throws { lock.lock(); defer { lock.unlock() }; guard !failed else { throw C4ColdChildFailure.deadline } }
    func fail() { lock.lock(); defer { lock.unlock() }; failed = true }
}
#endif
