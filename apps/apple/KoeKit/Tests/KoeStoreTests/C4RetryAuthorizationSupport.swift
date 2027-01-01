#if os(macOS)
import Foundation
import GRDB
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

actor C4RetrySource: DownloadSource {
    let fixture: PR46Fixture
    let selections: [ListingSelection]
    let partialNames: Set<String>
    let stable: ItemID?
    private var verifies = 0
    private var starts: [UUID] = []
    private var initialBytes: [Int] = []
    init(_ fixture: PR46Fixture, selections: [ListingSelection], partialNames: Set<String> = [], stable: ItemID? = nil) {
        self.fixture = fixture; self.selections = selections; self.partialNames = partialNames; self.stable = stable
    }
    func verify(_ request: DownloadRequest) async -> DownloadVerification {
        verifies += 1
        guard let selected = selections.first(where: { $0.entry.originalName == request.entry.originalName }) else { return .changed }
        return await DownloadSelectionVerifier(sessions: fixture.sessions, lists: fixture.listing, baseline: selected.userSnapshot).check(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        starts.append(attempt)
        if let stable {
            let bytes = try c4Database(fixture.reference) { db in
                try Int.fetchOne(db, sql: "SELECT c.effective_bytes FROM c4_task_items i JOIN c4_task_checkpoints c ON c.attempt_id=i.current_attempt_id WHERE i.item_id=? ORDER BY c.sequence DESC LIMIT 1", arguments: [stable.rawValue.uuidString.lowercased()]) ?? -1
            }
            initialBytes.append(bytes)
        }
        let stream = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        if partialNames.contains(request.entry.originalName) {
            let head = try Frame(command: 0x0245, body: pr46U32(UInt32(fixture.bytes.count))).encoded()
            let partial = try Frame(command: 0x0345, body: pr46U32(21) + Data(fixture.bytes.prefix(21))).encoded()
            stream.continuation.yield(.bytes(attempt: attempt, head + partial))
            stream.continuation.finish(throwing: DownloadIssue.invalidTransfer)
        } else {
            stream.continuation.yield(.bytes(attempt: attempt, try pr46Wire(fixture.bytes)))
            stream.continuation.yield(.windowEnded(attempt: attempt)); stream.continuation.finish()
        }
        return .init(outcome: .sent, input: stream.stream)
    }
    func end(attempt: UUID) {}
    func counts() -> (Int, [UUID], [Int]) { (verifies, starts, initialBytes) }
}

actor C4RetryPublicationStop: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    let name: String
    init(_ base: DownloadRegistrationPolicy, name: String) { self.base = base; self.name = name }
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: p) }
    func prepare(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, material m: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: p, material: m) }
    func validatePublication(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan) async throws {
        try await base.validatePublication(c, permit: p, plan: v)
        if c.request.entry.originalName == name { throw StoreIssue.storageUnavailable }
    }
    func commit(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: p, plan: v, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: p, plan: v) }
    func releaseResources(_ c: ManagedDownloadContext) async { await base.releaseResources(c) }
}

// What can happen to an earlier attempt's part while a newer retry is pending.
enum C4RetryPartFault: String, CaseIterable, Sendable { case moved, published }

struct C4RetryOld: Sendable {
    let fixture: PR46Fixture
    let queue: DownloadQueue
    let journal: TaskJournalDownloadJournal
    let source: C4RetrySource
    let policy: DownloadRegistrationPolicy
    let batch: BatchID
    let stable: ItemID
    let runtime: UUID
    let report: DownloadReport
    let otherCopy: LocalCopy
    let otherStable: ItemID
    static func make(managed: Bool, knownPart: Bool = false) async throws -> Self {
        let f = try await PR46Fixture.make(), batch = BatchID(), target = ItemID(), other = ItemID()
        let base = DownloadRegistrationPolicy(library: f.library, selections: f.choices, sessions: f.sessions, lists: f.listing, batchID: batch)
        let policy: (any ManagedDownloadPolicy)?
        if !managed { policy = nil }
        else if knownPart { policy = C4RetryPublicationStop(base, name: f.choices[0].entry.originalName) }
        else { policy = base }
        let source = C4RetrySource(f, selections: f.choices, partialNames: knownPart ? [] : [f.choices[0].entry.originalName])
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let completed = try await queue.enqueue(f.request(1)), runtime = try await queue.enqueue(f.request(0))
        let snapshot = await queue.snapshot()
        try await journal.approve([try .init(queued: snapshot.items[0], selection: f.choices[1], stableItemID: other),
                                   try .init(queued: snapshot.items[1], selection: f.choices[0], stableItemID: target)])
        let firstStream = await queue.events(for: completed), targetStream = await queue.events(for: runtime)
        try await queue.start()
        let first = try await c4DurableFinished(firstStream)
        guard case .saved(let copy) = first.download else { throw PR46SetupFailure.incompleteControl }
        let report = try await c4DurableFinished(targetStream)
        guard case .failed = report.download else { throw PR46SetupFailure.incompleteControl }
        // Finished is emitted before post-close progress/diagnostics. A terminal
        // guard query is made on the actor after its synchronous retirement.
        return .init(fixture: f, queue: queue, journal: journal, source: source, policy: base,
                     batch: batch, stable: target, runtime: runtime, report: report, otherCopy: copy, otherStable: other)
    }
    func receipt() async throws -> DownloadPublicationReceipt {
        let history = try await TaskJournalStore(library: fixture.library).history(for: batch)
        guard let id = history?.items.first(where: { $0.id == stable })?.attempts.last?.id.rawValue,
              let receipt = await policy.observation(for: id)?.receipt else { throw PR46SetupFailure.incompleteControl }
        return receipt
    }
    func disturb(_ receipt: DownloadPublicationReceipt, _ fault: C4RetryPartFault) throws {
        let root = fixture.reference.location, part = root.appendingPathComponent(receipt.part.value)
        switch fault {
        case .moved: try FileManager.default.moveItem(at: part, to: fixture.parent.appendingPathComponent("retained-earlier-part"))
        case .published: try FileManager.default.linkItem(at: part, to: root.appendingPathComponent(receipt.proposedCopy.relativePath.value))
        }
    }
    func item() async throws -> TaskJournalItemHistory {
        let history = try await TaskJournalStore(library: fixture.library).history(for: batch)
        guard let value = history?.items.first(where: { $0.id == stable }) else { throw PR46SetupFailure.incompleteControl }
        return value
    }
    func fresh(_ index: Int = 0) async throws -> ListingSelection {
        let refreshed = try await fixture.listing.refresh()
        guard refreshed.isDownloadReady else { throw PR46SetupFailure.incompleteControl }
        return try await fixture.listing.prepareSelection(refreshed.snapshot.entries[index])
    }
    func currentAttempt() async throws -> AttemptID {
        let history = try await TaskJournalStore(library: fixture.library).history(for: batch)
        guard let id = history?.items.first(where: { $0.id == stable })?.currentAttemptID else { throw PR46SetupFailure.incompleteControl }
        return id
    }
    // The actual persistent C3 inventory, unlike fresh()'s supplied empty list.
    func persistentListing() async throws -> RecordingListing {
        let f = fixture
        let listing = RecordingListing(sessions: f.sessions, adapter: PR46ListWire(entries: f.choices.map(\.entry), traffic: f.traffic),
            inventory: c4RetryInventory(library: f.library, batch: batch, item: stable, replacing: try await currentAttempt()))
        guard try await f.listing.refresh().isDownloadReady,
              try await listing.refresh().isDownloadReady else { throw PR46SetupFailure.incompleteControl }
        return listing
    }
    func cleanup() async { await queue.shutdown(); await fixture.cleanup() }
}

func c4RetryInventory(library: KoeLibrary, batch: BatchID, item: ItemID, replacing: AttemptID) -> LibraryCandidateInventory {
    LibraryCandidateInventory(library: library, retrying: .init(batchID: batch, itemID: item, replacing: replacing))
}

struct C4RetryNew: Sendable {
    let queue: DownloadQueue
    let journal: TaskJournalDownloadJournal
    let source: C4RetrySource
    let runtime: UUID
    let approval: TaskJournalQueueApproval
    static func make(_ old: C4RetryOld, selection: ListingSelection, stopPublication: Bool = false) async throws -> Self {
        let f = old.fixture
        let source = C4RetrySource(f, selections: [selection], stable: old.stable)
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: old.batch)
        let base = DownloadRegistrationPolicy(library: f.library, selection: selection, sessions: f.sessions, lists: f.listing, batchID: old.batch, mode: .manualRetry)
        let policy: any ManagedDownloadPolicy
        if stopPublication { policy = C4RetryPublicationStop(base, name: selection.entry.originalName) } else { policy = base }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let request = DownloadRequest(session: selection.session, entry: selection.entry, candidate: selection.candidate, forceDownload: selection.forceDownload)
        let runtime = try await queue.enqueue(request), snapshot = await queue.snapshot()
        let approval = try TaskJournalQueueApproval(queued: snapshot.items[0], selection: selection, stableItemID: old.stable, mode: .manualRetry)
        return .init(queue: queue, journal: journal, source: source, runtime: runtime, approval: approval)
    }
    func authorize(after previous: C4RetryNew) async throws { try await journal.authorizeRetry(from: previous.queue, item: previous.runtime, approval: approval) }
    func authorize(_ old: C4RetryOld) async throws { try await journal.authorizeRetry(from: old.queue, item: old.runtime, approval: approval) }
    func run() async throws -> DownloadReport {
        let stream = await queue.events(for: runtime)
        try await queue.start(); return try await c4DurableFinished(stream)
    }
}

actor C4RetryHeldWrite: DownloadLifecycleJournal {
    let base: TaskJournalDownloadJournal
    let gate: PR46Gate
    init(_ base: TaskJournalDownloadJournal, _ gate: PR46Gate) { self.base = base; self.gate = gate }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        try await base.record(checkpoint)
        if checkpoint.phase == .receiving { await gate.hold() }
    }
}
#endif
