#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeStore

@Suite(.storeExecutor) struct TaskJournalBatchListTests {
    @Test func libraryWithoutTaskHistoryListsNothingAndInstallsNothing() async throws {
        let f = try await PR46Fixture.make(), store = TaskJournalStore(library: f.library)
        let before = try c4Files(f.reference, includingModificationDates: true)
        #expect(try await store.batches().isEmpty)
        #expect(try await store.batches(unfinishedOnly: true).isEmpty)
        #expect(try c4Files(f.reference, includingModificationDates: true) == before)
        await f.cleanup()
    }

    @Test func newestBatchComesFirstAndOnlyRegisteredOrCancelledItemsAreFinished() async throws {
        let f = try await PR46Fixture.make(), store = TaskJournalStore(library: f.library)
        try await store.prepare()
        func seeds() throws -> [TaskJournalItemSeed] { try f.choices.map { try TaskJournalItemSeed(selection: $0) } }
        let untouched = BatchID(), cancelled = BatchID(), failed = BatchID()
        try await store.createBatch(untouched, items: seeds())
        let cancelledItems = try seeds()
        try await store.createBatch(cancelled, items: cancelledItems)
        for item in cancelledItems {
            let binding = try await c4Start(store, cancelled, item)
            try await store.record(c4Checkpoint(binding, 2, .settled, 0, issue: .cancelled), for: binding)
        }
        let failedItems = try seeds()
        try await store.createBatch(failed, items: failedItems)
        let first = try await c4Start(store, failed, failedItems[0])
        try await store.record(c4Checkpoint(first, 2, .settled, 0, issue: .stalled), for: first)
        let second = try await c4Start(store, failed, failedItems[1])
        try await store.record(c4Checkpoint(second, 2, .settled, 0, issue: .cancelled), for: second)
        #expect(try await store.batches() == [
            .init(id: failed, itemCount: 2, registeredCount: 0, cancelledCount: 1),
            .init(id: cancelled, itemCount: 2, registeredCount: 0, cancelledCount: 2),
            .init(id: untouched, itemCount: 2, registeredCount: 0, cancelledCount: 0)
        ])
        #expect(try await store.batches().map(\.unfinishedCount) == [1, 0, 2])
        #expect(try await store.batches(unfinishedOnly: true).map(\.id) == [failed, untouched])
        await f.cleanup()
    }

    @Test(arguments: [DownloadLifecyclePhase.receiving, .cancelRequested, .interrupted])
    func attemptWithoutAConfirmedEndIsUnfinished(phase: DownloadLifecyclePhase) async throws {
        let f = try await PR46Fixture.make(count: 1), store = TaskJournalStore(library: f.library), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0])
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        try await store.record(c4Checkpoint(binding, 2, phase, 0, issue: .cancelled), for: binding)
        #expect(try await store.batches(unfinishedOnly: true).map(\.id) == [batch])
        await f.cleanup()
    }

    @Test func actualRegistrationOutranksAJournalThatNeverRecordedTheEnd() async throws {
        let f = try await PR46Fixture.make(count: 1), store = TaskJournalStore(library: f.library), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0])
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let receipt = try await c4PublishForHistory(f, batch, seed, binding)
        #expect(try await store.batches(unfinishedOnly: true).map(\.id) == [batch])
        #expect(try await DownloadRegistrationHandoff(library: f.library).commit(receipt.intent.operationID).state == .registered)
        #expect(try await store.batches() == [.init(id: batch, itemCount: 1, registeredCount: 1, cancelledCount: 0)])
        #expect(try await store.batches(unfinishedOnly: true).isEmpty)
        await f.cleanup()
    }

    @Test func cancelledAttemptWithASavedFileAwaitingRegistrationIsUnfinished() async throws {
        let f = try await PR46Fixture.make(count: 1), store = TaskJournalStore(library: f.library), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0])
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let receipt = try await c4PublishForHistory(f, batch, seed, binding)
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_registration_fault BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        #expect(try await DownloadRegistrationHandoff(library: f.library).commit(receipt.intent.operationID).state == .savedPendingRegistration)
        try await store.record(c4Checkpoint(binding, 2, .settled, binding.targetBytes, issue: .cancelled), for: binding)
        #expect(try await store.batches(unfinishedOnly: true) == [.init(id: batch, itemCount: 1, registeredCount: 0, cancelledCount: 0)])
        await f.cleanup()
    }

    // Cancelled while the card's list was checked: the intent exists, but no file does.
    // Startup reconciliation calls that pendingReview and must not reopen the item.
    @Test func cancelledAttemptWithOnlyAnIntentStaysFinishedAfterReconciliation() async throws {
        let f = try await PR46Fixture.make(count: 1), store = TaskJournalStore(library: f.library), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), handoff = DownloadRegistrationHandoff(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed), intent = c4HistoryIntent(f, batch, seed, binding)
        try await handoff.persistIntent(intent)
        try await store.record(c4Checkpoint(binding, 2, .settled, 0, operation: intent.operationID.rawValue, issue: .cancelled), for: binding)
        let finished = [TaskJournalBatchSummary(id: batch, itemCount: 1, registeredCount: 0, cancelledCount: 1)]
        #expect(try await store.batches() == finished)
        #expect(try await handoff.reconcile().map(\.state) == [.pendingReview])
        #expect(try await store.batches() == finished)
        #expect(try await store.batches(unfinishedOnly: true).isEmpty)
        await f.cleanup()
    }

    // The same state with a receipt names a real file, so the item stays unfinished.
    @Test func cancelledAttemptWithAReceiptAwaitingReviewIsUnfinished() async throws {
        let f = try await PR46Fixture.make(count: 1), store = TaskJournalStore(library: f.library), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0])
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        _ = try await c4PublishForHistory(f, batch, seed, binding)
        try c4Database(f.reference) { db in try db.execute(sql: "UPDATE download_registration_handoffs SET state='pendingReview'") }
        try await store.record(c4Checkpoint(binding, 2, .settled, binding.targetBytes, issue: .cancelled), for: binding)
        #expect(try await store.batches(unfinishedOnly: true) == [.init(id: batch, itemCount: 1, registeredCount: 0, cancelledCount: 0)])
        await f.cleanup()
    }

    @Test func listingWritesNothingSendsNothingAndHoldsNoRuntimeOccupancy() async throws {
        let f = try await PR46Fixture.make(), store = TaskJournalStore(library: f.library), batch = BatchID()
        let seeds = try f.choices.map { try TaskJournalItemSeed(selection: $0) }
        try await store.prepare(); try await store.createBatch(batch, items: seeds)
        _ = try await c4Start(store, batch, seeds[0])
        let before = try c4Files(f.reference, includingModificationDates: true), traffic = await f.traffic.snapshot()
        #expect(try await store.batches(unfinishedOnly: true).map(\.id) == [batch])
        #expect(try c4Files(f.reference, includingModificationDates: true) == before)
        #expect(await f.traffic.snapshot() == traffic)
        // A claimed runtime pin would keep the writer lock past close.
        await f.library.close()
        let reopened = try await KoeLibrary.open(.openExisting(f.reference))
        #expect(try await TaskJournalStore(library: reopened).batches(unfinishedOnly: true).map(\.id) == [batch])
        await reopened.close()
        await f.cleanup()
    }

    @Test func oneThousandItemsAndBatchesFromRealSQLiteAreListedWithMeasuredTime() async throws {
        let f = try await PR46Fixture.make(count: 1), store = TaskJournalStore(library: f.library), count = 1_000
        try await store.prepare()
        try c4Database(f.reference) { db in
            for index in 0..<count {
                let batch = UUID().uuidString.lowercased(), item = UUID().uuidString.lowercased(), attempt = UUID().uuidString.lowercased()
                try db.execute(sql: "INSERT INTO c4_task_batches VALUES(?,?)", arguments: [batch, f.reference.libraryID.rawValue.uuidString.lowercased()])
                try db.execute(sql: "INSERT INTO c4_task_items VALUES(?,?,0,'SYNTHETIC-LIST',?,'20260101000000',100,?)",
                               arguments: [item, batch, "entry-\(index)", attempt])
                try db.execute(sql: "INSERT INTO c4_task_attempts VALUES(?,?,1,?,'ordinary',100,NULL,NULL)",
                               arguments: [attempt, item, UUID().uuidString.lowercased()])
                try db.execute(sql: "INSERT INTO c4_task_checkpoints VALUES(?,1,'waiting',0,100,NULL)", arguments: [attempt])
                try db.execute(sql: "INSERT INTO c4_task_checkpoints VALUES(?,2,'settled',0,100,?)",
                               arguments: [attempt, index % 2 == 0 ? "cancelled" : "stalled"])
            }
        }
        let clock = ContinuousClock(), started = clock.now
        let unfinished = try await store.batches(unfinishedOnly: true)
        let elapsed = started.duration(to: clock.now)
        print("TASK78_MEASURED batches=\(count) unfinished=\(unfinished.count) elapsed=\(elapsed)")
        #expect(unfinished.count == 500)
        #expect(try await store.batches().count == count)
        await f.cleanup()
    }
}
#endif
