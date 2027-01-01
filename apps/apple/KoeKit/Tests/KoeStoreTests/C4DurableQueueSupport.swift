#if os(macOS)
import Foundation
import GRDB
import KoeDownload
import KoeStore

struct C4DurableTraffic: Sendable {
    let verifiedAfterSQL: [Bool]
    let attempts: [UUID]
    let ended: Int
}
actor C4DurableSource: DownloadSource {
    let root: ManagedLibraryRoot
    let stableItem: ItemID
    let bytes: Data
    let bytewise: Bool
    private var checks: [Bool] = []
    private var starts: [UUID] = []
    private var ends = 0
    init(root: ManagedLibraryRoot, stableItem: ItemID, bytes: Data, bytewise: Bool = false) {
        self.root = root; self.stableItem = stableItem; self.bytes = bytes; self.bytewise = bytewise
    }
    func verify(_ request: DownloadRequest) throws -> DownloadVerification {
        let key = stableItem.rawValue.uuidString.lowercased()
        let count = try c4Database(root) { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM c4_task_items i JOIN c4_task_checkpoints c ON c.attempt_id=i.current_attempt_id
                WHERE i.item_id=? AND c.sequence=2 AND c.phase='connecting' AND c.effective_bytes=0
                """, arguments: [key])
        }
        checks.append(count == 1)
        return .unchanged
    }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        starts.append(attempt)
        let stream = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        let wire = try pr46Wire(bytes)
        if bytewise {
            for byte in wire { stream.continuation.yield(.bytes(attempt: attempt, Data([byte]))) }
        } else { stream.continuation.yield(.bytes(attempt: attempt, wire)) }
        stream.continuation.yield(.windowEnded(attempt: attempt)); stream.continuation.finish()
        return .init(outcome: .sent, input: stream.stream)
    }
    func end(attempt: UUID) { ends += 1 }
    func traffic() -> C4DurableTraffic { .init(verifiedAfterSQL: checks, attempts: starts, ended: ends) }
}

actor C4DurablePolicyWitness: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    let root: ManagedLibraryRoot
    let stableItem: ItemID
    private var checks: [Bool] = []
    init(base: DownloadRegistrationPolicy, root: ManagedLibraryRoot, stableItem: ItemID) {
        self.base = base; self.root = root; self.stableItem = stableItem
    }
    func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        let count = try c4Database(root) { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM c4_task_items i JOIN c4_task_checkpoints c ON c.attempt_id=i.current_attempt_id
                WHERE i.item_id=? AND c.attempt_id=? AND c.sequence=2 AND c.phase='connecting'
                """, arguments: [stableItem.rawValue.uuidString.lowercased(), context.attemptID.uuidString.lowercased()])
        }
        checks.append(count == 1)
        return try await base.begin(context)
    }
    func validateRequest(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: p) }
    func prepare(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, material m: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: p, material: m) }
    func validatePublication(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: p, plan: v) }
    func commit(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: p, plan: v, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: p, plan: v) }
    func releaseResources(_ context: ManagedDownloadContext) async { await base.releaseResources(context) }
    func observations() -> [Bool] { checks }
}

actor C4DurableHeldAcknowledgement: DownloadLifecycleJournal {
    let journal: TaskJournalDownloadJournal
    let gate: PR46Gate
    private var held = false
    init(_ journal: TaskJournalDownloadJournal, gate: PR46Gate) { self.journal = journal; self.gate = gate }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        try await journal.record(checkpoint) // REAL SQL before the acknowledgement gate
        if !held { held = true; await gate.hold() }
    }
}

func c4DurableFinished(_ stream: AsyncThrowingStream<DownloadEvent, any Error>) async throws -> DownloadReport {
    for try await event in stream { if case .finished(let report) = event { return report } }
    throw PR46SetupFailure.incompleteControl
}

func c4DurableApproval(_ queue: DownloadQueue, fixture: PR46Fixture, stable: ItemID) async throws -> TaskJournalQueueApproval {
    let snapshot = await queue.snapshot()
    guard let item = snapshot.items.first else { throw PR46SetupFailure.incompleteControl }
    return try TaskJournalQueueApproval(queued: item, selection: fixture.choices[0], stableItemID: stable)
}
#endif
