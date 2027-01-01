#if os(macOS)
import Foundation
import GRDB
import KoeDownload
import KoeSession
@testable import KoeStore

// nil means no journal activity or reservation is held. The probe never keeps a pin.
func c4Occupancy(_ library: KoeLibrary) async -> StoreIssue? {
    await c2Issue {
        let owner = try await library.taskJournalRuntimeOwner()
        let held = try await library.reserveTaskJournalQuiescence(owner: owner)
        try await library.cancelTaskJournalQuiescence(held, owner: owner)
    }
}
func c4Reopen(_ fixture: PR46Fixture) async -> StoreIssue? {
    await fixture.library.close()
    return await c2Issue {
        let reopened = try await KoeLibrary.open(.openExisting(fixture.reference)); await reopened.close()
    }
}
extension C4RetryOld {
    func undo(_ receipt: DownloadPublicationReceipt, _ fault: C4RetryPartFault) throws {
        let root = fixture.reference.location
        switch fault {
        case .moved: try FileManager.default.moveItem(at: fixture.parent.appendingPathComponent("retained-earlier-part"), to: root.appendingPathComponent(receipt.part.value))
        case .published: try FileManager.default.removeItem(at: root.appendingPathComponent(receipt.proposedCopy.relativePath.value))
        }
    }
}

// One real journalled Queue whose C2 begin refuses, so no operation reaches the
// Queue. `kept` is an unrelated copy that the library already holds.
func c4RefusedBegin(_ f: PR46Fixture, batch: BatchID, kept: LocalCopy, base: DownloadRegistrationPolicy,
                    policy: any ManagedDownloadPolicy) async throws -> C4RetryOld {
    let stable = ItemID(), source = C4RetrySource(f, selections: [f.choices[0]])
    let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
    let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
    let runtime = try await queue.enqueue(f.request(0))
    try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
    let stream = await queue.events(for: runtime)
    try await queue.start()
    let report = try await c4DurableFinished(stream), counts = await source.counts()
    guard case .failed = report.download, counts.0 == 0, counts.1.isEmpty else { throw PR46SetupFailure.incompleteControl }
    return .init(fixture: f, queue: queue, journal: journal, source: source, policy: base, batch: batch,
                 stable: stable, runtime: runtime, report: report, otherCopy: kept, otherStable: ItemID())
}
func c4KeptCopy(_ f: PR46Fixture) async throws -> LocalCopy {
    guard case .saved(let copy) = try await repairDownload(f, 1).report.download else { throw PR46SetupFailure.incompleteControl }
    return copy
}
func c4Policy(_ f: PR46Fixture, _ batch: BatchID) -> DownloadRegistrationPolicy {
    .init(library: f.library, selections: f.choices, sessions: f.sessions, lists: f.listing, batchID: batch)
}
// The real library preflight refuses before any intent: its session is gone.
func c4DisconnectedPolicy(_ f: PR46Fixture, _ batch: BatchID) async -> DownloadRegistrationPolicy {
    let traffic = PR46Traffic(); await traffic.disconnect()
    return DownloadRegistrationPolicy(library: f.library, selections: f.choices,
        sessions: PR46Sessions(f.choices[0].session, traffic: traffic), lists: f.listing, batchID: batch)
}

// The real intent is committed, but the permit never reaches the Queue.
struct C4BeginReturnLost: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        _ = try await base.begin(c); throw StoreIssue.storageUnavailable
    }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: permit) }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: permit, material: material) }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: permit, plan: plan) }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: permit, plan: plan, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: permit, plan: plan) }
}

// Cancels one armed task at the library's next SQL statement, then does nothing.
final class C4CancelAtNextStatement: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, any Error>?
    func arm(_ value: Task<Void, any Error>) { lock.lock(); task = value; lock.unlock() }
    private func fire() { lock.lock(); let value = task; task = nil; lock.unlock(); value?.cancel() }
    func install(on library: KoeLibrary) async throws {
        try await library.withValidatedDatabase { database in
            try database.validatedRead { connection in connection.trace { _ in self.fire() } }
        }
    }
}

// Rows as one committed start would leave them: attempt 2, waiting, current.
func c4InsertSecondAttempt(_ root: ManagedLibraryRoot, item: ItemID, attempt: UUID, epoch: UUID, bytes: Int) throws {
    let item = item.rawValue.uuidString.lowercased(), attempt = attempt.uuidString.lowercased(), epoch = epoch.uuidString.lowercased()
    try c4Database(root) { db in
        try db.execute(sql: "INSERT INTO c4_task_attempts(attempt_id,item_id,ordinal,process_epoch,historical_mode,target_bytes) VALUES(?,?,2,?,'manualRetry',?)",
                       arguments: [attempt, item, epoch, bytes])
        try db.execute(sql: "INSERT INTO c4_task_checkpoints(attempt_id,sequence,phase,effective_bytes,target_bytes) VALUES(?,1,'waiting',0,?)", arguments: [attempt, bytes])
        try db.execute(sql: "UPDATE c4_task_items SET current_attempt_id=? WHERE item_id=?", arguments: [attempt, item])
    }
}
func c4RemoveSecondAttempt(_ root: ManagedLibraryRoot, item: ItemID, attempt: UUID, previous: AttemptID) throws {
    let item = item.rawValue.uuidString.lowercased(), attempt = attempt.uuidString.lowercased()
    try c4Database(root) { db in
        try db.execute(sql: "UPDATE c4_task_items SET current_attempt_id=? WHERE item_id=?", arguments: [previous.rawValue.uuidString.lowercased(), item])
        try db.execute(sql: "DELETE FROM c4_task_checkpoints WHERE attempt_id=?", arguments: [attempt])
        try db.execute(sql: "DELETE FROM c4_task_attempts WHERE attempt_id=?", arguments: [attempt])
    }
}
#endif
