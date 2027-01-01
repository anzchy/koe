#if os(macOS)
import Foundation
import Darwin
import KoeDownload
import KoeStore

private actor C4ColdSource: DownloadSource {
    let fixture: C4ProcessFixture
    let payload: Data
    private var begins = 0, ends = 0
    init(_ fixture: C4ProcessFixture, payload: Data) { self.fixture = fixture; self.payload = payload }
    private func note(_ line: String) throws {
        let path = fixture.sandbox.appendingPathComponent(C4ProcessFixture.trafficName)
        let fd = Darwin.open(path.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw C4ProcessSetup.fixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: Data((line + "\n").utf8)); try file.synchronize()
    }
    func verify(_ request: DownloadRequest) throws -> DownloadVerification { try note("cold-verify"); return .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        begins += 1; try note("cold-begin")
        let stream = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        for part in try c4ProcessWire(payload) { stream.continuation.yield(.bytes(attempt: attempt, part)) }
        stream.continuation.yield(.windowEnded(attempt: attempt)); stream.continuation.finish()
        return .init(outcome: .sent, input: stream.stream)
    }
    func end(attempt: UUID) { ends += 1 }
    func counts() -> [Int] { [begins, ends] }
}

private actor C4ColdPublishingGate: DownloadLifecycleJournal {
    let base: TaskJournalDownloadJournal
    let gate: PR46Gate
    let arrivals: AsyncStream<Bool>.Continuation
    init(_ base: TaskJournalDownloadJournal, _ gate: PR46Gate, _ arrivals: AsyncStream<Bool>.Continuation) {
        self.base = base; self.gate = gate; self.arrivals = arrivals
    }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        try await base.record(checkpoint)
        if checkpoint.phase == .publishing { arrivals.yield(true); await gate.hold() }
    }
}

// These controls use a real managed Queue, receipt and outstanding publishing
// ack. They distinguish canonical lease and runtime-custody facts; they do
// NOT manufacture a cold retry grant from a boolean or history value.
struct C4ColdHeldFixture: Sendable {
    let fixture: C4ProcessFixture
    let library: KoeLibrary
    let queue: DownloadQueue
    let gate: PR46Gate
    let start: Task<Void, any Error>
    let watcher: Task<Void, Never>
    private let source: C4ColdSource
    static func make() async throws -> Self {
        let fixture = try C4ProcessFixture(), listing = try await C4ProcessListing.make(), gate = PR46Gate()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let adapter = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: fixture.batchID)
        let arrivals = AsyncStream<Bool>.makeStream()
        let source = C4ColdSource(fixture, payload: try c4ProcessPayload(0))
        let policy = DownloadRegistrationPolicy(library: library, selection: listing.choices[0], sessions: listing.sessions, lists: listing.listing, batchID: fixture.batchID)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.root.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: policy,
            lifecycleJournal: C4ColdPublishingGate(adapter, gate, arrivals.continuation))
        let selected = listing.choices[0]
        let runtime = try await queue.enqueue(.init(session: selected.session, entry: selected.entry, candidate: selected.candidate, forceDownload: selected.forceDownload))
        let queued = try requireCold(await queue.snapshot().items.first)
        try await adapter.approve([try TaskJournalQueueApproval(queued: queued, selection: selected, stableItemID: fixture.itemIDs[0])])
        let stream = await queue.events(for: runtime)
        let watcher = Task {
            _ = try? await c4DurableFinished(stream)
            arrivals.continuation.yield(false); arrivals.continuation.finish()
        }
        let start = Task { try await queue.start() }
        let reached = try await pr46Bounded {
            var iterator = arrivals.stream.makeAsyncIterator()
            guard let reached = await iterator.next() else { throw C4ProcessSetup.stageNotReached }
            return reached
        }
        guard reached else { throw C4ProcessSetup.stageNotReached }
        return .init(fixture: fixture, library: library, queue: queue, gate: gate, start: start, watcher: watcher, source: source)
    }
    func sourceCounts() async -> [Int] { await source.counts() }
    func finish() async {
        let cancellation = Task { await queue.cancelRemaining() }
        gate.open()
        _ = try? await start.value; await cancellation.value
        await queue.shutdown(); await watcher.value; await library.close()
    }
}

private func requireCold<Value>(_ value: Value?) throws -> Value {
    guard let value else { throw C4ProcessSetup.fixture }; return value
}
#endif
