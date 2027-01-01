#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeStore

@Suite(.storeExecutor) struct C4LocalReviewTests {
    @Test func strictReceiptAndExactPartYieldOnlyAPointInTimeObservation() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await TaskJournalStore(library: library).prepare()
        let intent = c2Intent(fixture), events = C4ReviewEvents()
        let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
        try await handoff.persistIntent(intent)
        let receipt = try c4RetainedReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        let before = try c4Files(fixture.root, includingModificationDates: true), observed = events.snapshot()
        for _ in 0..<2 {
            let review = try await handoff.localReview(for: intent.operationID)
            #expect(review.resolution?.operationID == intent.operationID)
            #expect(review.resolution?.attemptID == intent.attemptID)
            #expect(review.resolution?.state == .receiptDurable)
            #expect(review.resolution?.recovered == false)
            #expect(review.resolution?.registered == nil)
            #expect(review.retainedUnpublished?.part == receipt.part)
            #expect(review.retainedUnpublished?.object == receipt.partObject)
        }
        #expect(events.snapshot() == observed)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        #expect(try await library.registration(for: intent.operationID) == nil)
        await library.close()
    }

    @Test func absentReceiptMissingReplacedTargetAliasAndContentDriftRemainUnknown() async throws {
        for fault in ["noReceipt", "missing", "replaced", "target", "alias", "content"] {
            let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
            try await TaskJournalStore(library: library).prepare()
            let intent = c2Intent(fixture), events = C4ReviewEvents()
            let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
            try await handoff.persistIntent(intent)
            if fault != "noReceipt" {
                let receipt = try c4RetainedReceipt(fixture, intent: intent)
                try await handoff.persistValidatedReceipt(receipt)
                let part = fixture.root.location.appendingPathComponent(receipt.part.value)
                switch fault {
                case "missing": try FileManager.default.removeItem(at: part)
                case "replaced":
                    // Preserve the original inode so an identical-byte replacement
                    // cannot accidentally reuse it and invalidate the control.
                    try FileManager.default.moveItem(at: part, to: fixture.sandbox.appendingPathComponent("retained-old-part"))
                    try fixture.bytes.write(to: part, options: .withoutOverwriting)
                case "target":
                    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value), options: .withoutOverwriting)
                case "alias":
                    try FileManager.default.linkItem(at: part, to: fixture.root.location.appendingPathComponent("audio/unowned-alias"))
                default:
                    let file = try FileHandle(forWritingTo: part)
                    try file.seek(toOffset: UInt64(fixture.bytes.count - 1))
                    try file.write(contentsOf: Data([0x7f])); try file.synchronize(); try file.close()
                }
            }
            let before = try c4Files(fixture.root, includingModificationDates: true), observed = events.snapshot()
            let review = try await handoff.localReview(for: intent.operationID)
            #expect(review.resolution?.operationID == intent.operationID)
            #expect(review.resolution?.attemptID == intent.attemptID)
            #expect(review.resolution?.state == (fault == "noReceipt" ? .intended : .receiptDurable))
            #expect(review.resolution?.recovered == false)
            #expect(review.retainedUnpublished == nil) // unknown, never an absent/permit assertion
            #expect(events.snapshot() == observed)
            #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
            #expect(try await library.registration(for: intent.operationID) == nil)
            await library.close()
        }
    }

    @Test func registeredAndSavedFactsCannotBeDowngradedByLaterMissingFiles() async throws {
        for blockRegistration in [false, true] {
            let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
            try await TaskJournalStore(library: library).prepare()
            let intent = c2Intent(fixture), events = C4ReviewEvents()
            let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
            try await handoff.persistIntent(intent)
            let receipt = try c4RetainedReceipt(fixture, intent: intent)
            try await handoff.persistValidatedReceipt(receipt)
            let target = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
            try FileManager.default.linkItem(at: fixture.root.location.appendingPathComponent(receipt.part.value), to: target)
            if blockRegistration {
                try c4Database(fixture.root) { db in
                    try db.execute(sql: "CREATE TRIGGER c4_registration_abort BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic registration fault'); END")
                }
            }
            let committed = try await handoff.commit(intent.operationID)
            let expected: DownloadRegistrationState = blockRegistration ? .savedPendingRegistration : .registered
            #expect(committed.state == expected)
            try FileManager.default.moveItem(at: target, to: fixture.sandbox.appendingPathComponent("preserved-complete-copy"))
            let before = try c4Files(fixture.root, includingModificationDates: true), observed = events.snapshot()
            for _ in 0..<2 {
                let review = try await handoff.localReview(for: intent.operationID)
                #expect(review.resolution?.state == expected)
                #expect(review.resolution?.operationID == intent.operationID)
                #expect(review.resolution?.attemptID == intent.attemptID)
                #expect(review.resolution?.recovered == committed.recovered)
                #expect(review.resolution?.registered == committed.registered)
                #expect(review.retainedUnpublished == nil)
            }
            #expect(events.snapshot() == observed)
            #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
            #expect(try Data(contentsOf: fixture.sandbox.appendingPathComponent("preserved-complete-copy")) == fixture.bytes)
            await library.close()
        }
    }

    @Test func unknownLookupInstallsNothingAndReopenedReceiptRemainsReadOnly() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let events = C4ReviewEvents()
        let handoff = DownloadRegistrationHandoff(library: library, observer: { boundary, _ in events.record(boundary) })
        let fresh = try c4Files(fixture.root, includingModificationDates: true)
        let unknown = try await handoff.localReview(for: OperationID())
        #expect(unknown.resolution == nil && unknown.retainedUnpublished == nil)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == fresh)
        #expect(events.snapshot().isEmpty)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name IN ('business_migrations','download_registration_handoffs','c4_task_batches')") == 0)
        let intent = c2Intent(fixture)
        try await handoff.persistIntent(intent)
        let receipt = try c4RetainedReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        let reader = DownloadRegistrationHandoff(library: reopened, observer: { boundary, _ in events.record(boundary) })
        let before = try c4Files(fixture.root, includingModificationDates: true), observed = events.snapshot()
        let review = try await reader.localReview(for: intent.operationID)
        #expect(review.resolution?.state == .receiptDurable)
        #expect(review.resolution?.recovered == false)
        #expect(review.retainedUnpublished?.part == receipt.part)
        #expect(review.retainedUnpublished?.object == receipt.partObject)
        #expect(try c4Files(fixture.root, includingModificationDates: true) == before)
        #expect(events.snapshot() == observed)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name='c4_task_batches'") == 0)
        await reopened.close()
    }
}
#endif
