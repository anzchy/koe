#if os(macOS)
import Foundation
import GRDB
import KoeDownload
import Testing
@testable import KoeStore

// Real SQLite, real C1/C2 entry points and the existing synthetic fixtures.
private struct C2AttemptSetup {
    let fixture: C1Fixture
    let library: KoeLibrary
    let events: C4ReviewEvents
    let handoff: DownloadRegistrationHandoff

    init(installed: Bool = true) async throws {
        let fixture = try C1Fixture(), events = C4ReviewEvents()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        if installed { try await RetentionObservationStore(library: library).prepare() }
        self.fixture = fixture; self.library = library; self.events = events
        handoff = DownloadRegistrationHandoff(library: library,
            observer: { boundary, _ in events.record(boundary) })
    }
    // Reads twice: neither files, dates, database bytes nor events may change.
    func review(_ attempt: AttemptID) async throws -> DownloadRegistrationAttemptReview {
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let seen = events.snapshot()
        _ = try await handoff.localReview(forAttempt: attempt)
        let value = try await handoff.localReview(forAttempt: attempt)
        let after = try c4Files(fixture.root, includingModificationDates: true)
        #expect(after == before)
        #expect(events.snapshot() == seen)
        return value
    }
    func refusal(_ attempt: AttemptID) async throws -> StoreIssue? {
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let seen = events.snapshot()
        let issue = await c2Issue { _ = try await handoff.localReview(forAttempt: attempt) }
        let after = try c4Files(fixture.root, includingModificationDates: true)
        #expect(after == before)
        #expect(events.snapshot() == seen)
        return issue
    }
    func expectAbsent(_ attempt: AttemptID) async throws {
        guard case .noBoundOperation(let named) = try await review(attempt) else {
            Issue.record("expected a positive absence"); return
        }
        #expect(named == attempt)
    }
    func register(operation: OperationID? = nil, attempt: AttemptID? = nil) async throws {
        let base = fixture.registration
        let request = CompleteCopyRegistration(operationID: operation ?? base.operationID,
            attemptID: attempt ?? base.attemptID, recordingID: base.recordingID,
            source: base.source, copy: base.copy, title: base.title)
        try fixture.bytes.write(to: location(base.copy.relativePath), options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(request)
    }
    func saveReceipt(_ intent: DownloadRegistrationIntent) async throws -> DownloadPublicationReceipt {
        let receipt = try c4RetainedReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        return receipt
    }
    func publish(_ receipt: DownloadPublicationReceipt) throws {
        try FileManager.default.linkItem(at: location(receipt.part),
                                         to: location(receipt.proposedCopy.relativePath))
    }
    func location(_ path: ManagedRelativePath) -> URL {
        fixture.root.location.appendingPathComponent(path.value)
    }
    func execute(_ sql: String) throws { try c4Database(fixture.root) { try $0.execute(sql: sql) } }
}

@Suite(.storeExecutor) struct C2AttemptLocalReviewTests {
    @Test func bothTablesWithoutThisAttemptGiveAPositiveAbsence() async throws {
        let setup = try await C2AttemptSetup()
        try await setup.expectAbsent(AttemptID())
        // Unrelated registered and unregistered attempts do not hide absence.
        try await setup.register()
        let base = c2Intent(setup.fixture)
        try await setup.handoff.persistIntent(.init(libraryID: base.libraryID,
            operationID: OperationID(), attemptID: AttemptID(), batchID: BatchID(), itemID: ItemID(),
            recordingID: RecordingID(), source: base.source, selection: base.selection, mode: .ordinary))
        try await setup.expectAbsent(AttemptID())
        await setup.library.close()
    }

    @Test func missingHandoffTableIsUnknownAndIsNotInstalled() async throws {
        let setup = try await C2AttemptSetup(installed: false)
        guard case .unknown = try await setup.review(AttemptID()) else {
            Issue.record("a missing table is not an absence"); return
        }
        #expect(try c4Count(setup.fixture.root, """
            SELECT count(*) FROM sqlite_master
            WHERE name IN ('business_migrations','download_registration_handoffs')
            """) == 0)
        await setup.library.close()
    }

    // The process stops after persistIntent and before the journal records the
    // operation. The reopened history alone looks as if C2 had never started.
    @Test func intentIsFoundWhenTheJournalNeverRecordedItsOperation() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID()
        let seed = try TaskJournalItemSeed(selection: f.choices[0])
        let store = TaskJournalStore(library: f.library)
        try await store.prepare()
        try await store.createBatch(batch, items: [seed])
        let binding = try await c4Start(store, batch, seed), attempt = binding.attemptID
        let handoff = DownloadRegistrationHandoff(library: f.library)
        guard case .noBoundOperation(attempt) = try await handoff.localReview(forAttempt: attempt) else {
            Issue.record("journal rows alone are not a C2 binding"); return
        }
        let intent = c4HistoryIntent(f, batch, seed, binding)
        try await handoff.persistIntent(intent)
        await f.library.close()

        let library = try await KoeLibrary.open(.openExisting(f.reference))
        let history = try #require(try await TaskJournalStore(library: library).history(for: batch))
        let stored = try #require(history.items.first?.attempts.first)
        #expect(stored.id == attempt && stored.operationID == nil)
        // The consumer asks again in the same actor turn that then writes.
        let (fresh, rows) = try await library.withValidatedDatabase { db
            -> (DownloadRegistrationAttemptReview, Int?) in
            let value = try db.downloadAttemptReview(attempt)
            let rows = try db.validatedWrite {
                try Int.fetchOne($0, sql: "SELECT count(*) FROM c4_task_attempts")
            }
            return (value, rows)
        }
        #expect(rows == 1)
        guard case .bound(let found, let review) = fresh else {
            Issue.record("the durable intent must be reported"); return
        }
        #expect(found == intent)
        // C2 keeps the queue's runtime item ID, not C4's stable one.
        #expect(found.itemID.rawValue == binding.runtimeItemID && found.itemID != seed.id)
        #expect(review.resolution?.operationID == intent.operationID)
        #expect(review.receiptObservation == .noReceiptForBoundIntent)
        await library.close()
        await f.cleanup()
    }

    @Test(arguments: ["intended", "pendingReview", "savedPendingRegistration",
                      "receipt", "receiptMarkedIntended", "savedReceipt"])
    func boundAttemptKeepsTheCanonicalLocalReview(state: String) async throws {
        let setup = try await C2AttemptSetup(), intent = c2Intent(setup.fixture)
        try await setup.handoff.persistIntent(intent)
        var expected = DownloadRegistrationState.intended
        var observation = DownloadRegistrationReceiptObservation.receiptPresent
        var receipt: DownloadPublicationReceipt?
        switch state {
        case "intended": observation = .noReceiptForBoundIntent
        case "pendingReview", "savedPendingRegistration":
            try setup.execute("UPDATE download_registration_handoffs SET state='\(state)'")
            expected = try #require(DownloadRegistrationState(rawValue: state))
            observation = state == "pendingReview" ? .noReceiptForBoundIntent : .unknown
        case "receipt":
            receipt = try await setup.saveReceipt(intent)
            expected = .receiptDurable
        case "receiptMarkedIntended":
            _ = try await setup.saveReceipt(intent)
            try setup.execute("UPDATE download_registration_handoffs SET state='intended'")
        default:
            try setup.publish(try await setup.saveReceipt(intent))
            try setup.execute("""
                CREATE TRIGGER c2_attempt_abort BEFORE INSERT ON registration_operations
                BEGIN SELECT RAISE(ABORT,'synthetic registration fault'); END
                """)
            _ = try await setup.handoff.commit(intent.operationID)
            expected = .savedPendingRegistration
        }
        guard case .bound(let found, let review) = try await setup.review(intent.attemptID) else {
            Issue.record("a durable handoff must stay bound"); return
        }
        #expect(found == intent)
        #expect(review.resolution?.operationID == intent.operationID)
        #expect(review.resolution?.attemptID == intent.attemptID)
        #expect(review.resolution?.state == expected && review.resolution?.registered == nil)
        #expect(review.receiptObservation == observation)
        #expect(review.retainedUnpublished?.part == receipt?.part)
        #expect(review.retainedUnpublished?.object == receipt?.partObject)
        try await setup.expectAbsent(AttemptID())
        await setup.library.close()
    }

    @Test(arguments: ["noHandoffTable", "noHandoff", "intentAfterwards", "committed"])
    func registeredAttemptIsAlwaysTheStrongFact(origin: String) async throws {
        let setup = try await C2AttemptSetup(installed: origin != "noHandoffTable")
        let intent = c2Intent(setup.fixture)
        if origin == "committed" {
            try await setup.handoff.persistIntent(intent)
            let receipt = try await setup.saveReceipt(intent)
            try setup.publish(receipt)
            _ = try await setup.handoff.commit(intent.operationID)
            // Later file health cannot turn a committed fact into an absence.
            try FileManager.default.moveItem(at: setup.location(receipt.proposedCopy.relativePath),
                to: setup.fixture.sandbox.appendingPathComponent("complete-copy-kept.ogg"))
        } else {
            try await setup.register()
            if origin == "intentAfterwards" { try await setup.handoff.persistIntent(intent) }
        }
        let stored = try #require(try await setup.library.registration(for: intent.operationID))
        guard case .registered(let found) = try await setup.review(intent.attemptID) else {
            Issue.record("a registration must be reported"); return
        }
        #expect(found == stored && found.registration.attemptID == intent.attemptID)
        await setup.library.close()
    }

    @Test(arguments: ["twoOperations", "otherAttempt", "otherSource"])
    func disagreeingBindingsAreRefused(conflict: String) async throws {
        let setup = try await C2AttemptSetup(), base = c2Intent(setup.fixture)
        let name = conflict == "otherSource" ? "synthetic-other" : base.source.originalName
        let source = RecordingSource(id: SourceID(), verifiedSerial: base.source.verifiedSerial,
            originalName: name, recordedTime: base.source.recordedTime, byteCount: base.source.byteCount)
        try await setup.handoff.persistIntent(.init(libraryID: base.libraryID,
            operationID: base.operationID, attemptID: base.attemptID, batchID: base.batchID,
            itemID: base.itemID, recordingID: base.recordingID, source: source,
            selection: base.selection, mode: base.mode))
        let other = conflict == "otherAttempt" ? AttemptID() : base.attemptID
        try await setup.register(operation: conflict == "twoOperations" ? OperationID() : nil,
                                 attempt: other)
        for attempt in [base.attemptID, other] {
            let issue = try await setup.refusal(attempt)
            #expect(issue == .operationConflict)
        }
        await setup.library.close()
    }

    // Neither the affected attempt nor any other one may look unbound.
    @Test(arguments: ["checksum", "hiddenHandoff", "hiddenRegistration", "partPath",
                      "column", "ledgerGone", "future"])
    func alteredMetadataNeverBecomesAnAbsence(fault: String) async throws {
        let setup = try await C2AttemptSetup(), intent = c2Intent(setup.fixture)
        if fault == "hiddenRegistration" { try await setup.register() }
        else { try await setup.handoff.persistIntent(intent) }
        if fault == "partPath" { _ = try await setup.saveReceipt(intent) }
        let moved = UUID().uuidString.lowercased(), table = "download_registration_handoffs"
        let statement = switch fault {
        case "checksum": "UPDATE \(table) SET intent_checksum='\(String(repeating: "0", count: 64))'"
        case "hiddenHandoff": "UPDATE \(table) SET attempt_id='\(moved)'"
        case "hiddenRegistration": "UPDATE registration_operations SET attempt_id='\(moved)'"
        case "partPath": "UPDATE \(table) SET part_path='audio/.partial-synthetic-wrong'"
        case "column": "ALTER TABLE \(table) ADD COLUMN unexpected TEXT"
        case "ledgerGone": "DROP TABLE business_migrations"
        default: "PRAGMA user_version=2"
        }
        try setup.execute(statement)
        for attempt in [intent.attemptID, AttemptID()] {
            let issue = try await setup.refusal(attempt)
            #expect(issue == (fault == "future" ? .unsupportedVersion : .storageUnavailable))
        }
        await setup.library.close()
    }
}
#endif
