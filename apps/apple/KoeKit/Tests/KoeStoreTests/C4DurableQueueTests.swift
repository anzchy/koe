#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeStore

@Suite(.serialized, .storeExecutor) struct C4DurableQueueTests {
    @Test func realCommittedConnectingPrecedesSourceAndPreservesSavedBytes() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        let approval = try await c4DurableApproval(queue, fixture: f, stable: stable)
        try await journal.approve([approval])
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        let traffic = await source.traffic()
        #expect(traffic.verifiedAfterSQL == [true] && traffic.attempts.count == 1)
        let item = try #require(try await store.history(for: batch)?.items.first)
        let attempt = try #require(item.attempts.first)
        #expect(item.id == stable && item.id.rawValue != runtime)
        #expect(attempt.id.rawValue == traffic.attempts.first)
        #expect(attempt.checkpoints.prefix(2).map(\.sequence) == [1, 2])
        #expect(attempt.checkpoints.prefix(2).map(\.phase) == [.waiting, .connecting])
        #expect(attempt.checkpoints.prefix(2).map(\.effectiveBytes) == [0, 0])
        await queue.shutdown(); await f.cleanup()
    }

    @Test func actualConnectingTransactionFailureBlocksC2AndSourceAndCannotReportSaved() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let policy = C4DurablePolicyWitness(base: DownloadRegistrationPolicy(library: f.library, selections: f.choices, sessions: f.sessions, lists: f.listing, batchID: batch), root: f.reference, stableItem: stable)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_durable_fault BEFORE INSERT ON c4_task_checkpoints WHEN NEW.sequence=2 BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        #expect(report.download == .failed(.storageFailure))
        #expect(await policy.observations().isEmpty)
        let traffic = await source.traffic()
        #expect(traffic.verifiedAfterSQL.isEmpty && traffic.attempts.isEmpty)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_checkpoints") == 1)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM download_registration_handoffs") == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.reference.location.appendingPathComponent("audio").path).isEmpty)
        await queue.shutdown(); await f.cleanup()
    }

    @Test func cancelAfterSQLCommitBeforeAcknowledgementCannotReviveTheAttempt() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let gate = PR46Gate(), held = C4DurableHeldAcknowledgement(journal, gate: gate)
        let cancelled = AsyncStream<Void>.makeStream()
        defer { cancelled.continuation.finish() }
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in if phase == .cancellationObserved { cancelled.continuation.yield(()) } })
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), publicationProbe: probe, lifecycleJournal: held)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime), start = Task { try await queue.start() }
        await gate.ready()
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_checkpoints") == 2)
        let cancel = Task { await queue.cancelRemaining() }
        var iterator = cancelled.stream.makeAsyncIterator()
        let observed = await iterator.next()
        #expect(observed != nil)
        gate.open()
        try await start.value; await cancel.value
        #expect(try await c4DurableFinished(stream).download == .cancelled)
        let traffic = await source.traffic()
        #expect(traffic.verifiedAfterSQL.isEmpty && traffic.attempts.isEmpty)
        await queue.shutdown(); await f.cleanup()
    }

    @Test func exactReplayRequiresMatchingRealSQLAndCannotOverwriteModifiedOrOldMessages() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let value = try DownloadLifecycleCheckpoint(itemID: runtime, attemptID: UUID(), processEpoch: UUID(), sequence: 1, phase: .connecting, effectiveBytes: 0, targetBytes: UInt64(f.bytes.count))
        try await journal.record(value)
        let before = try c4Files(f.reference)
        try await journal.record(value)
        #expect(try c4Files(f.reference) == before)
        let changed = try DownloadLifecycleCheckpoint(itemID: runtime, attemptID: value.attemptID, processEpoch: value.processEpoch, sequence: 1, phase: .connecting, effectiveBytes: 1, targetBytes: value.targetBytes)
        #expect(await c2Issue { try await journal.record(changed) } == .operationConflict)
        let old = try DownloadLifecycleCheckpoint(itemID: runtime, attemptID: UUID(), processEpoch: value.processEpoch, sequence: 1, phase: .connecting, effectiveBytes: 0, targetBytes: value.targetBytes)
        #expect(await c2Issue { try await journal.record(old) } == .operationConflict)
        try c4Database(f.reference) { db in try db.execute(sql: "UPDATE c4_task_checkpoints SET effective_bytes=1 WHERE sequence=2") }
        let modified = try c4Files(f.reference)
        #expect(await c2Issue { try await journal.record(value) } == .operationConflict)
        #expect(try c4Files(f.reference) == modified)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_checkpoints") == 2)
        await queue.shutdown(); await f.cleanup()
    }

    @Test func unapprovedQueueItemFailsClosedWithoutInstallingOrSending() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library))
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request()), stream = await queue.events(for: runtime)
        try await queue.start()
        #expect(try await c4DurableFinished(stream).download == .failed(.storageFailure))
        let traffic = await source.traffic()
        #expect(traffic.verifiedAfterSQL.isEmpty && traffic.attempts.isEmpty)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM sqlite_master WHERE name='c4_task_batches'") == 0)
        await queue.shutdown(); await f.cleanup()
    }

    @Test func managedSuccessfulSaveMustRecordRealLifecycleAndC2RegisteredFact() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let policy = C4DurablePolicyWitness(base: DownloadRegistrationPolicy(library: f.library, selections: f.choices, sessions: f.sessions, lists: f.listing, batchID: batch), root: f.reference, stableItem: stable)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download, report.registration?.state == .registered else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        #expect(await policy.observations() == [true])
        #expect(try c4Count(f.reference, "SELECT count(*) FROM registration_operations") == 1)
        let attempt = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        let phases = Set(attempt.checkpoints.map(\.phase.rawValue))
        let required: Set<String> = ["waiting", "connecting", "receiving", "validating", "publishing", "settled"]
        #expect(required.isSubset(of: phases)) // behavior RED: actual Queue currently emits connecting only
        #expect(attempt.reopenState == .registered) // behavior RED: actual C2 fact is not yet journal-bound
        await queue.shutdown(); await f.cleanup()
    }

    @Test func bytewiseInputNeedsBoundedDurableProgressWithTheActualFinalByteCount() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes, bytewise: true)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        let checkpoints = try #require(try await store.history(for: batch)?.items.first?.attempts.first?.checkpoints)
        #expect(checkpoints.count <= 16) // independent bound, far below one SQL write per input byte
        #expect(checkpoints.contains { $0.effectiveBytes == UInt64(f.bytes.count) }) // real missing observation RED
        #expect(await source.traffic().verifiedAfterSQL == [true])
        await queue.shutdown(); await f.cleanup()
    }
}
#endif
