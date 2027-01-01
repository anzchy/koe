#if os(macOS)
import Foundation
import KoeDownload
import KoeStore

actor C4RuntimeForwardingJournal: DownloadLifecycleJournal, DownloadLifecycleRetirementReceiving {
    let base: TaskJournalDownloadJournal
    let gate: PR46Gate?
    private var drop: Bool
    private var proof: DownloadQueueRetirement?
    init(_ base: TaskJournalDownloadJournal, gate: PR46Gate? = nil, drop: Bool = false) {
        self.base = base; self.gate = gate; self.drop = drop
    }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        try await base.record(checkpoint)
        if checkpoint.phase == .publishing, let gate { await gate.hold() }
    }
    func retireQueue(_ value: DownloadQueueRetirement) async throws {
        proof = value
        if !drop { try await base.retireQueue(value) }
    }
    func forwardCaptured() async throws {
        guard let proof else { throw PR46SetupFailure.incompleteControl }
        try await base.retireQueue(proof)
    }
    func captured() -> DownloadQueueRetirement? { proof }
}

// Existing record-only wrappers use the real call's TaskLocal notification
// route; no reflection, resource proof or canonical cleanup is implemented here.
actor C4RuntimeTransparentJournal: DownloadLifecycleJournal {
    let base: TaskJournalDownloadJournal
    init(_ base: TaskJournalDownloadJournal) { self.base = base }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws { try await base.record(checkpoint) }
}

struct C4RuntimeColdNew: Sendable {
    let queue: DownloadQueue
    let journal: TaskJournalDownloadJournal
    let source: C4RetrySource
    let approval: TaskJournalQueueApproval
    let runtime: UUID
    static func make(_ old: C4RetryOld, stable: ItemID? = nil, index: Int = 0,
                     observer: (@Sendable (TaskJournalColdCommit) throws -> Void)? = nil) async throws -> Self {
        let fresh = try await old.fresh(index), id = stable ?? old.stable, f = old.fixture
        let source = C4RetrySource(f, selections: [fresh], stable: id)
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: old.batch, coldCommitObserver: observer)
        let policy = DownloadRegistrationPolicy(library: f.library, selection: fresh, sessions: f.sessions, lists: f.listing, batchID: old.batch, mode: .manualRetry)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let runtime = try await queue.enqueue(.init(session: fresh.session, entry: fresh.entry, candidate: fresh.candidate, forceDownload: fresh.forceDownload))
        guard let queued = await queue.snapshot().items.first else { throw PR46SetupFailure.incompleteControl }
        let approval = try TaskJournalQueueApproval(queued: queued, selection: fresh, stableItemID: id, mode: .manualRetry)
        return .init(queue: queue, journal: journal, source: source, approval: approval, runtime: runtime)
    }
    func run() async throws -> DownloadReport {
        let stream = await queue.events(for: runtime)
        try await queue.start(); return try await c4DurableFinished(stream)
    }
}
func c4RuntimePrevious(_ old: C4RetryOld, stable: ItemID? = nil) async throws -> AttemptID {
    let history = try await TaskJournalStore(library: old.fixture.library).history(for: old.batch)
    guard let id = history?.items.first(where: { $0.id == (stable ?? old.stable) })?.currentAttemptID else { throw PR46SetupFailure.incompleteControl }
    return id
}
#endif
