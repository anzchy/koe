#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeStore

@Suite(.storeExecutor) struct C4TaskJournalHistoryTests {
    @Test func publicBatchOrderAndStableIDsSurviveReopenAndIndependentSQLiteReader() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seeds = try f.choices.map { try TaskJournalItemSeed(selection: $0) }
        let store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: seeds)
        try await store.createBatch(batch, items: seeds)
        let conflict = await c2Issue { try await store.createBatch(batch, items: Array(seeds.reversed())) }
        #expect(conflict == .operationConflict)
        let bytes = f.rootForC4.appendingPathComponent("audio/synthetic-sentinel")
        try f.bytes.write(to: bytes, options: .withoutOverwriting)
        await f.library.close()
        let reopened = try await KoeLibrary.open(.openExisting(f.reference))
        let traffic = await f.traffic.snapshot()
        let history = try #require(try await TaskJournalStore(library: reopened).history(for: batch))
        #expect(history.items.map(\.id) == seeds.map(\.id))
        #expect(history.items.map(\.position) == [0, 1])
        #expect(history.items.allSatisfy { $0.currentAttemptID == nil && $0.attempts.isEmpty })
        #expect(try Data(contentsOf: bytes) == f.bytes)
        #expect(await f.traffic.snapshot() == traffic)
        await reopened.close()
        let independent = try await StoreTestBlocking.run { [reference = f.reference] in
            try c4ReadInSQLiteProcess(reference, "SELECT item_id FROM c4_task_items ORDER BY position;")
        }
        #expect(independent == seeds.map { $0.id.rawValue.uuidString.lowercased() })
    }

    @Test func secondItemFailureRollsBackWholeBatchBeforeSuccessfulRetry() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seeds = try f.choices.map { try TaskJournalItemSeed(selection: $0) }
        let store = TaskJournalStore(library: f.library)
        try await store.prepare()
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_item_fault BEFORE INSERT ON c4_task_items WHEN NEW.position=1 BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        #expect(await c2Issue { try await store.createBatch(batch, items: seeds) } == .storageUnavailable)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_batches") == 0)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_items") == 0)
        try c4Database(f.reference) { try $0.execute(sql: "DROP TRIGGER c4_item_fault") }
        try await store.createBatch(batch, items: seeds)
        #expect(try await store.history(for: batch)?.items.map(\.id) == seeds.map(\.id))
        await f.library.close()
    }

    @Test func pointerFailureRollsBackAttemptOrdinalAndInitialZeroCheckpoint() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), attempt = AttemptID(), epoch = UUID(), runtime = UUID()
        let store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_pointer_fault BEFORE UPDATE OF current_attempt_id ON c4_task_items BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let issue = await c2Issue { _ = try await store.startAttempt(in: batch, item: seed, attemptID: attempt, runtimeItemID: runtime, processEpoch: epoch, mode: .ordinary, replacing: nil) }
        #expect(issue == .storageUnavailable)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_attempts") == 0)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_checkpoints") == 0)
        #expect(try await store.history(for: batch)?.items.first?.currentAttemptID == nil)
        try c4Database(f.reference) { try $0.execute(sql: "DROP TRIGGER c4_pointer_fault") }
        let binding = try await store.startAttempt(in: batch, item: seed, attemptID: attempt, runtimeItemID: runtime, processEpoch: epoch, mode: .ordinary, replacing: nil)
        #expect(binding.runtimeItemID == runtime && binding.itemID == seed.id)
        #expect(runtime != seed.id.rawValue) // explicit unequal-domain mapping
        let history = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(history.ordinal == 1 && history.checkpoints.map(\.effectiveBytes) == [0])
        await f.library.close()
    }

    @Test func newAttemptStartsAtZeroAndLateOldMessagesCannotOverwriteItOrOtherItems() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seeds = try f.choices.map { try TaskJournalItemSeed(selection: $0) }
        let store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: seeds)
        let old = try await c4Start(store, batch, seeds[0])
        let other = try await c4Start(store, batch, seeds[1])
        try await store.record(c4Checkpoint(old, 2, .receiving, 21), for: old)
        try await store.record(c4Checkpoint(other, 2, .receiving, 17), for: other)
        try await store.record(c4Checkpoint(old, 3, .settled, 21, issue: .invalidTransfer), for: old)
        let fresh = try TaskJournalItemSeed(id: seeds[0].id, selection: f.choices[0])
        let next = try await store.startAttempt(in: batch, item: fresh, attemptID: AttemptID(), runtimeItemID: UUID(), processEpoch: UUID(), mode: .manualRetry, replacing: old.attemptID)
        try await store.createBatch(batch, items: seeds) // idempotence cannot reset pointers
        let before = try c4Files(f.reference)
        #expect(await c2Issue { try await store.record(c4Checkpoint(old, 4, .receiving, 30), for: old) } == .operationConflict)
        #expect(try c4Files(f.reference) == before)
        let items = try #require(try await store.history(for: batch)?.items)
        #expect(items[0].currentAttemptID == next.attemptID)
        #expect(items[0].attempts.map(\.ordinal) == [1, 2])
        #expect(items[0].attempts[0].checkpoints.map(\.effectiveBytes) == [0, 21, 21])
        #expect(items[0].attempts[1].checkpoints.map(\.effectiveBytes) == [0])
        #expect(items[0].attempts[1].historicalMode == .manualRetry)
        #expect(items[1].attempts[0].checkpoints.map(\.effectiveBytes) == [0, 17])
        await f.library.close()
    }

    @Test func wrongSubjectEpochTargetDuplicateGapAndRegressiveBytesAreRejectedWithoutWrites() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let invalid = [
            try c4Checkpoint(binding, 2, .receiving, 1, runtimeItem: UUID()),
            try c4Checkpoint(binding, 2, .receiving, 1, attempt: UUID()),
            try c4Checkpoint(binding, 2, .receiving, 1, epoch: UUID()),
            try c4Checkpoint(binding, 2, .receiving, 1, target: binding.targetBytes + 1),
            try c4Checkpoint(binding, 1, .waiting, 0),
            try c4Checkpoint(binding, 3, .receiving, 1)
        ]
        for checkpoint in invalid {
            let before = try c4Files(f.reference)
            #expect(await c2Issue { try await store.record(checkpoint, for: binding) } == .operationConflict)
            #expect(try c4Files(f.reference) == before)
        }
        try await store.record(c4Checkpoint(binding, 2, .receiving, 20), for: binding)
        #expect(await c2Issue { try await store.record(c4Checkpoint(binding, 3, .receiving, 19), for: binding) } == .operationConflict)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_checkpoints") == 2)
        await f.library.close()
    }

    @Test func checkpointInsertFailureIsAtomicAndCanBeRetriedWithTheSameSequence() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_checkpoint_fault BEFORE INSERT ON c4_task_checkpoints WHEN NEW.sequence=2 BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let before = try c4Files(f.reference)
        #expect(await c2Issue { try await store.record(c4Checkpoint(binding, 2, .receiving, 13), for: binding) } == .storageUnavailable)
        #expect(try c4Files(f.reference) == before)
        try c4Database(f.reference) { try $0.execute(sql: "DROP TRIGGER c4_checkpoint_fault") }
        try await store.record(c4Checkpoint(binding, 2, .receiving, 13), for: binding)
        #expect(try await store.history(for: batch)?.items.first?.attempts.first?.checkpoints.map(\.effectiveBytes) == [0, 13])
        await f.library.close()
    }

    @Test func actualC2RegisteredFactWinsOverHistoricalFailureAndReadDoesNotMutate() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let receipt = try await c4PublishForHistory(f, batch, seed, binding)
        let resolution = try await DownloadRegistrationHandoff(library: f.library).commit(receipt.intent.operationID)
        #expect(resolution.state == .registered)
        let registered = try #require(resolution.registered)
        let acknowledgement = ManagedRegistrationAcknowledgement(operationID: receipt.intent.operationID.rawValue,
            attemptID: binding.attemptID.rawValue, state: .registered,
            recordingID: registered.registration.recordingID.rawValue, copyID: registered.registration.copy.id.rawValue)
        try await store.record(c4Checkpoint(binding, 2, .settled, binding.targetBytes, operation: receipt.intent.operationID.rawValue, registration: acknowledgement, issue: .storageFailure), for: binding)
        let before = try c4Files(f.reference, includingModificationDates: true), traffic = await f.traffic.snapshot()
        let attempt = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(attempt.reopenState == .registered)
        #expect(attempt.registration?.registered == registered)
        #expect(attempt.recordingID == registered.registration.recordingID)
        #expect(attempt.checkpoints.last?.issue == .storageFailure)
        #expect(try c4Files(f.reference, includingModificationDates: true) == before)
        #expect(await f.traffic.snapshot() == traffic)
        await f.library.close()
    }

    @Test func unknownC2OutcomeCannotReplaceCurrentAttemptOrReleaseAnyWork() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), store = TaskJournalStore(library: f.library)
        let unopened = try c4Files(f.reference)
        #expect(try await store.history(for: batch) == nil)
        #expect(try c4Files(f.reference) == unopened)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let intent = c4HistoryIntent(f, batch, seed, binding)
        try await DownloadRegistrationHandoff(library: f.library).persistIntent(intent)
        try await store.record(c4Checkpoint(binding, 2, .commitUnknown, 0, operation: intent.operationID.rawValue), for: binding)
        #expect(await c2Issue { _ = try await store.startAttempt(in: batch, item: seed, attemptID: AttemptID(), runtimeItemID: UUID(), processEpoch: UUID(), mode: .manualRetry, replacing: binding.attemptID) } == .operationConflict)
        let traffic = await f.traffic.snapshot(), before = try c4Files(f.reference)
        let history = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(history.reopenState == .commitOutcomeUnknown)
        #expect(history.registration?.state == .intended)
        #expect(history.recordingID == nil)
        #expect(try c4Files(f.reference) == before)
        #expect(await f.traffic.snapshot() == traffic)
        await f.library.close()
    }
    @Test func savedPendingC2FactAndCompleteBytesSurviveJournalFailure() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let receipt = try await c4PublishForHistory(f, batch, seed, binding)
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_registration_fault BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let actual = try await DownloadRegistrationHandoff(library: f.library).commit(receipt.intent.operationID)
        #expect(actual.state == .savedPendingRegistration)
        let acknowledgement = ManagedRegistrationAcknowledgement(operationID: receipt.intent.operationID.rawValue,
            attemptID: binding.attemptID.rawValue, state: .savedPendingRegistration)
        try await store.record(c4Checkpoint(binding, 2, .settled, binding.targetBytes,
            operation: receipt.intent.operationID.rawValue, registration: acknowledgement, issue: .storageFailure), for: binding)
        let history = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(history.reopenState == .savedPendingRegistration)
        #expect(history.registration?.registered == nil)
        #expect(history.recordingID == nil)
        #expect(try Data(contentsOf: f.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)) == f.bytes)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM registration_operations") == 0)
        await f.library.close()
    }

    @Test func wrongC2AttemptOrMissingOperationCannotBeAttachedToCurrentHistory() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seeds = try f.choices.map { try TaskJournalItemSeed(selection: $0) }, store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: seeds)
        let first = try await c4Start(store, batch, seeds[0]), second = try await c4Start(store, batch, seeds[1])
        let intent = c4HistoryIntent(f, batch, seeds[1], second)
        try await DownloadRegistrationHandoff(library: f.library).persistIntent(intent)
        for operation in [intent.operationID.rawValue, UUID()] {
            let before = try c4Files(f.reference)
            let issue = await c2Issue { try await store.record(c4Checkpoint(first, 2, .commitUnknown, 0, operation: operation), for: first) }
            #expect(issue == .operationConflict)
            #expect(try c4Files(f.reference) == before)
        }
        let owned = c4HistoryIntent(f, batch, seeds[0], first)
        try await DownloadRegistrationHandoff(library: f.library).persistIntent(owned)
        let forged = ManagedRegistrationAcknowledgement(operationID: owned.operationID.rawValue,
            attemptID: first.attemptID.rawValue, state: .registered, recordingID: UUID(), copyID: UUID())
        let before = try c4Files(f.reference)
        let falseRegistration = await c2Issue {
            try await store.record(c4Checkpoint(first, 2, .settled, first.targetBytes,
                operation: owned.operationID.rawValue, registration: forged), for: first)
        }
        #expect(falseRegistration == .operationConflict)
        #expect(try c4Files(f.reference) == before)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_checkpoints") == 2)
        await f.library.close()
    }

    @Test func allClosedIssueCodesRoundTripThroughPublicHistoryAndRealRows() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0]), store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed)
        let issues: [DownloadIssue] = [.invalidSize, .invalidTransfer, .invalidOgg, .missingCompletion, .stalled,
            .completionTimeout, .storageFailure, .cancelled, .staleAttempt, .sendUnconfirmed,
            .reselectRequired, .stateUnknown, .busy, .invalidOrder]
        for (index, issue) in issues.enumerated() {
            try await store.record(c4Checkpoint(binding, UInt64(index + 2), .receiving, 0, issue: issue), for: binding)
        }
        let history = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(history.checkpoints.compactMap(\.issue) == issues)
        let codes = try await StoreTestBlocking.run { [reference = f.reference] in
            try c4ReadInSQLiteProcess(reference, "SELECT issue_code FROM c4_task_checkpoints WHERE issue_code IS NOT NULL ORDER BY sequence;")
        }
        #expect(codes == ["invalidSize", "invalidTransfer", "invalidOgg", "missingCompletion", "stalled", "completionTimeout",
                          "storageFailure", "cancelled", "staleAttempt", "sendUnconfirmed", "reselectRequired", "stateUnknown", "busy", "invalidOrder"])
        await f.library.close()
    }

    @Test func reusedAttemptIDAndChangedFreshSourceCannotMoveAnyPointer() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seeds = try f.choices.map { try TaskJournalItemSeed(selection: $0) }, store = TaskJournalStore(library: f.library)
        try await store.prepare(); try await store.createBatch(batch, items: seeds)
        let first = try await c4Start(store, batch, seeds[0])
        try await store.record(c4Checkpoint(first, 2, .settled, 0), for: first)
        let before = try c4Files(f.reference)
        let duplicate = await c2Issue {
            _ = try await store.startAttempt(in: batch, item: seeds[1], attemptID: first.attemptID,
                runtimeItemID: UUID(), processEpoch: UUID(), mode: .ordinary, replacing: nil)
        }
        #expect(duplicate == .operationConflict)
        let changed = try TaskJournalItemSeed(id: seeds[0].id, selection: f.choices[1])
        let mismatchedSource = await c2Issue {
            _ = try await store.startAttempt(in: batch, item: changed, attemptID: AttemptID(),
                runtimeItemID: UUID(), processEpoch: UUID(), mode: .manualRetry, replacing: first.attemptID)
        }
        #expect(mismatchedSource == .operationConflict)
        #expect(try c4Files(f.reference) == before)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM c4_task_attempts") == 1)
        await f.library.close()
    }

}
#endif
