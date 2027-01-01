#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeStore

// Private candidate for the frozen receiver, not installed in the C3 tree.
// All fixture helpers are the receiver's existing real SQLite/C2 helpers.
@Suite(.storeExecutor) struct C2LocalReviewReceiptEvidenceTests {
    @Test func absentIntentDoesNotBecomePositiveAbsenceOrInstallSchema() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let events = C4ReviewEvents()
        let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let review = try await handoff.localReview(for: OperationID())
        #expect(review.receiptObservation == .unknown)
        #expect(review.resolution == nil && review.retainedUnpublished == nil)
        #expect(events.snapshot().isEmpty)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name='download_registration_handoffs'") == 0)
        await library.close()
    }

    @Test func exactIntendedWithoutReceiptProducesOnlyReadOnlyBoundFact() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let events = C4ReviewEvents(), intent = c2Intent(fixture)
        let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
        try await handoff.persistIntent(intent)
        let before = try c4Files(fixture.root, includingModificationDates: true), observed = events.snapshot()
        for _ in 0..<2 {
            let review = try await handoff.localReview(for: intent.operationID)
            #expect(review.receiptObservation == .noReceiptForBoundIntent)
            #expect(review.resolution?.operationID == intent.operationID && review.resolution?.attemptID == intent.attemptID)
            #expect(review.resolution?.state == .intended && review.resolution?.registered == nil)
            #expect(review.retainedUnpublished == nil)
        }
        #expect(events.snapshot() == observed)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name='c4_task_batches'") == 0)
        await library.close()
    }

    @Test(arguments: [false, true])
    func decodedReceiptIsPresentEvenIfStateWasRewrittenToIntended(_ rawIntended: Bool) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let events = C4ReviewEvents(), intent = c2Intent(fixture)
        let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
        try await handoff.persistIntent(intent)
        let receipt = try c4RetainedReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        if rawIntended {
            try c4Database(fixture.root) { db in
                try db.execute(sql: "UPDATE download_registration_handoffs SET state='intended' WHERE operation_id=?", arguments: [intent.operationID.rawValue.uuidString.lowercased()])
            }
        }
        let before = try c4Files(fixture.root, includingModificationDates: true), observed = events.snapshot()
        let review = try await handoff.localReview(for: intent.operationID)
        #expect(review.receiptObservation == .receiptPresent)
        #expect(review.resolution?.state == (rawIntended ? .intended : .receiptDurable))
        if rawIntended { #expect(review.retainedUnpublished == nil) }
        else { #expect(review.retainedUnpublished?.part == receipt.part && review.retainedUnpublished?.object == receipt.partObject) }
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(receipt.part.value)) == fixture.bytes)
        #expect(events.snapshot() == observed)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        await library.close()
    }

    @Test(arguments: ["pendingReview", "savedPendingRegistration"])
    func receiptlessStateIsNoReceiptOnlyWhileNothingWasSaved(_ state: String) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        try c4Database(fixture.root) { db in
            try db.execute(sql: "UPDATE download_registration_handoffs SET state=? WHERE operation_id=?", arguments: [state, intent.operationID.rawValue.uuidString.lowercased()])
        }
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let review = try await handoff.localReview(for: intent.operationID)
        // Startup reconcile() turns a receipt-less intent into pendingReview.
        // A saved state claims a physical copy, so it must remain unknown.
        #expect(review.receiptObservation == (state == "pendingReview" ? .noReceiptForBoundIntent : .unknown))
        #expect(review.resolution?.state.rawValue == state && review.retainedUnpublished == nil)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        await library.close()
    }

    @Test func committedFactOverridesReceiptlessIntendedState() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(fixture.registration)
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let review = try await handoff.localReview(for: intent.operationID)
        #expect(review.receiptObservation == .unknown)
        #expect(review.resolution?.state == .registered)
        #expect(review.resolution?.registered?.registration.recordingID == fixture.registration.recordingID)
        #expect(review.retainedUnpublished == nil)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        await library.close()
    }

    @Test(arguments: [false, true])
    func receiptBackedSavedAndRegisteredFactsAreNotDowngradedAfterFileMoves(_ blockRegistration: Bool) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try c4RetainedReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        let target = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        try FileManager.default.linkItem(at: fixture.root.location.appendingPathComponent(receipt.part.value), to: target)
        if blockRegistration {
            try c4Database(fixture.root) { db in
                try db.execute(sql: "CREATE TRIGGER c2_evidence_abort BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic registration fault'); END")
            }
        }
        let committed = try await handoff.commit(intent.operationID)
        let expected: DownloadRegistrationState = blockRegistration ? .savedPendingRegistration : .registered
        #expect(committed.state == expected)
        let held = fixture.sandbox.appendingPathComponent("complete-copy-kept.ogg")
        try FileManager.default.moveItem(at: target, to: held)
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let review = try await handoff.localReview(for: intent.operationID)
        #expect(review.receiptObservation == .receiptPresent)
        #expect(review.resolution?.state == expected && review.resolution?.registered == committed.registered)
        #expect(review.retainedUnpublished == nil)
        #expect(try Data(contentsOf: held) == fixture.bytes)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        await library.close()
    }

    @Test(arguments: ["checksum", "path", "future"])
    func malformedOrFutureMetadataFailsClosedWithoutWriting(_ fault: String) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        if fault == "path" {
            let receipt = try c4RetainedReceipt(fixture, intent: intent)
            try await handoff.persistValidatedReceipt(receipt)
        }
        try c4Database(fixture.root) { db in
            switch fault {
            case "checksum": try db.execute(sql: "UPDATE download_registration_handoffs SET intent_checksum=?", arguments: [String(repeating: "0", count: 64)])
            case "path": try db.execute(sql: "UPDATE download_registration_handoffs SET part_path='audio/.partial-synthetic-wrong'")
            default: try db.execute(sql: "PRAGMA user_version=2")
            }
        }
        let before = try c4Files(fixture.root, includingModificationDates: true)
        let expected: StoreIssue = fault == "future" ? .unsupportedVersion : .storageUnavailable
        await #expect(throws: expected) { try await handoff.localReview(for: intent.operationID) }
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        await library.close()
    }
}
#endif
