#if os(macOS)
import Foundation
import Darwin
import CryptoKit
import GRDB
import Testing
@testable import KoeStore

private func storageIntent(_ fixture: C1Fixture, source: RecordingSource? = nil, mode: DownloadRegistrationMode = .forcedDownload) -> DownloadRegistrationIntent {
    DownloadRegistrationIntent(libraryID: fixture.root.libraryID, operationID: OperationID(), attemptID: AttemptID(),
        batchID: BatchID(), itemID: ItemID(), recordingID: RecordingID(), source: source ?? fixture.registration.source,
        selection: .init(sessionGeneration: UUID(), selectionID: UUID(), independentCount: 1, observedCount: 1, matchingTargets: 1),
        mode: mode, title: "synthetic-provisional-title")
}
private func storageReceipt(_ fixture: C1Fixture, intent: DownloadRegistrationIntent,
                            disposition: DownloadPublicationDisposition = .publishNew) throws -> DownloadPublicationReceipt {
    let part = try ManagedRelativePath("audio/.partial-" + UUID().uuidString.lowercased())
    let location = fixture.root.location.appendingPathComponent(part.value)
    try fixture.bytes.write(to: location, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: location); try file.synchronize(); try file.close()
    var object = stat()
    guard lstat(location.path, &object) == 0 else { throw StoreIssue.storageUnavailable }
    let id = CopyID(), old = fixture.registration.copy
    let copy = LibraryCopy(id: id, relativePath: try ManagedRelativePath("audio/" + id.rawValue.uuidString.lowercased() + ".ogg"),
        byteCount: old.byteCount, sha256: old.sha256, evidence: .p1StrictOgg)
    return DownloadPublicationReceipt(intent: intent, part: part, proposedCopy: copy,
        partObject: .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)), disposition: disposition)
}
private func storageLink(_ receipt: DownloadPublicationReceipt, root: ManagedLibraryRoot) throws {
    try FileManager.default.linkItem(at: root.location.appendingPathComponent(receipt.part.value),
        to: root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value))
}
private func storageRegisterOriginal(_ fixture: C1Fixture, library: KoeLibrary) async throws {
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
}

@Suite(.storeExecutor) struct DownloadRegistrationStorageTests {
    @Test func unknownOperationQueriesDoNotInventAnIntentOrApplyBusinessDDL() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library)
        #expect(try await handoff.resolution(for: OperationID()) == nil)
        #expect(try await handoff.reconcile().isEmpty)
        let untouched = try await library.withValidatedDatabase { database in
            try database.validatedRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('business_migrations','download_registration_handoffs')") == 0 }
        }
        #expect(untouched)
        await library.close()
    }

    @Test func businessDDLAndAppliedRegistrationRollbackTogetherThenRetryDurably() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let failing = LibraryBusinessMigration(registration: .init(identifier: "synthetic.fail.3", owner: "Synthetic", sequence: 3),
            checksum: String(repeating: "a", count: 64), apply: { db in
                try db.execute(sql: "CREATE TABLE synthetic_must_rollback(value INTEGER)")
                throw StoreIssue.storageUnavailable
            }, validate: { _ in })
        await #expect(throws: StoreIssue.storageUnavailable) {
            try await library.withValidatedDatabase { try $0.applyBusinessMigrations([.downloadRegistration, failing]) }
        }
        let absent = try await library.withValidatedDatabase { database in
            try database.validatedRead { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('business_migrations','download_registration_handoffs','synthetic_must_rollback')") == 0
                    && Int.fetchOne(db, sql: "SELECT count(*) FROM migration_registrations WHERE sequence>1") == 0
            }
        }
        #expect(absent)
        let intent = storageIntent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent); try await handoff.persistIntent(intent)
        let counts = try await library.withValidatedDatabase { database in
            try database.validatedRead { db in
                [try Int.fetchOne(db, sql: "SELECT count(*) FROM business_migrations") ?? -1,
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM download_registration_handoffs") ?? -1,
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM logical_recordings") ?? -1,
                 try Int.fetchOne(db, sql: "PRAGMA user_version") ?? -1]
            }
        }
        #expect(counts == [LibraryDatabase.businessMigrations.count + 1,1,0,1]) // seed + applied catalog; intent invents no logical recording
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await DownloadRegistrationHandoff(library: reopened).resolution(for: intent.operationID)?.state == .intended)
        await reopened.close()
    }

    @Test func appliedDescriptorConflictCannotExecuteDDLAndFutureBusinessVersionRefusesOpen() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await DownloadRegistrationHandoff(library: library).persistIntent(storageIntent(fixture))
        let knownCatalog = LibraryDatabase.businessMigrations
        let appliedC2 = try #require(knownCatalog.first { $0.registration.identifier == "c2.download-registration.v1" })
        let bad = LibraryBusinessMigration(registration: .init(identifier: appliedC2.registration.identifier,
            owner: "WrongOwner", sequence: appliedC2.registration.sequence),
            checksum: String(repeating: "f", count: 64), apply: { db in try db.execute(sql: "CREATE TABLE synthetic_forbidden(value INTEGER)") }, validate: { _ in })
        // Preserve the complete known catalog so truncation cannot mask the
        // intended already-applied owner/checksum conflict with a future error.
        let conflictingCatalog = knownCatalog.map { $0.registration.identifier == appliedC2.registration.identifier ? bad : $0 }
        await #expect(throws: StoreIssue.operationConflict) {
            try await library.withValidatedDatabase { try $0.applyBusinessMigrations(conflictingCatalog) }
        }
        #expect(try await library.withValidatedDatabase { database in
            try database.validatedRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master WHERE name='synthetic_forbidden'") == 0 }
        })
        let nextSequence = (knownCatalog.map { $0.registration.sequence }.max() ?? 1) + 1
        let future = LibraryBusinessMigration(registration: .init(identifier: "synthetic.future.\(nextSequence)", owner: "Synthetic", sequence: nextSequence),
            checksum: String(repeating: "c", count: 64), apply: { db in try db.execute(sql: "CREATE TABLE synthetic_future(value INTEGER)") },
            validate: { db in guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name='synthetic_future'") == 1 else { throw StoreIssue.storageUnavailable } })
        try await library.withValidatedDatabase { try $0.applyBusinessMigrations(knownCatalog + [future]) }
        await library.close()
        let location = LibraryLayout(root: fixture.root).databaseLocation, before = try Data(contentsOf: location)
        await #expect(throws: StoreIssue.unsupportedVersion) { try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: location) == before)
    }

    @Test func receiptOverwriteAndUnboundPublishedCloneFailClosedWithoutDeletingEitherFile() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = storageIntent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        let changed = DownloadPublicationReceipt(intent: receipt.intent, part: try ManagedRelativePath("audio/.partial-unowned"),
            proposedCopy: receipt.proposedCopy, partObject: receipt.partObject, disposition: receipt.disposition)
        await #expect(throws: StoreIssue.operationConflict) { try await handoff.persistValidatedReceipt(changed) }
        let part = fixture.root.location.appendingPathComponent(receipt.part.value)
        let target = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        try FileManager.default.copyItem(at: part, to: target) // same bytes but NOT the receipt inode
        let result = try await handoff.reconcile()
        #expect(result.first?.state == .pendingReview)
        #expect(try await library.registration(for: intent.operationID) == nil)
        #expect(try Data(contentsOf: part) == fixture.bytes && Data(contentsOf: target) == fixture.bytes)
        await library.close()
    }

    @Test func retroactiveReceiptAndReceiptBlobTamperCannotGrantRegistration() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library), intent = storageIntent(fixture)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent)
        try storageLink(receipt, root: fixture.root)
        await #expect(throws: StoreIssue.operationConflict) { try await handoff.persistValidatedReceipt(receipt) }
        #expect(try await handoff.resolution(for: intent.operationID)?.state == .intended)
        // Separate properly receipted operation, then corrupt only its stored
        // payload. No caller-controlled path should be consulted from that blob.
        let next = storageIntent(fixture); try await handoff.persistIntent(next)
        let valid = try storageReceipt(fixture, intent: next); try await handoff.persistValidatedReceipt(valid)
        let op = next.operationID.rawValue.uuidString.lowercased()
        try await library.withValidatedDatabase { database in
            try database.validatedWrite { try $0.execute(sql: "UPDATE download_registration_handoffs SET receipt_json=? WHERE operation_id=?", arguments: [Data("{}".utf8),op]) }
        }
        await #expect(throws: StoreIssue.storageUnavailable) { _ = try await handoff.reconcile() }
        #expect(try await library.registration(for: next.operationID) == nil)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(valid.part.value)) == fixture.bytes)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)) == fixture.bytes)
        await library.close()
    }

    @Test func registrationFailurePreservesPhysicalFactAndRollsBackAllRecordingRows() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = storageIntent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt); try storageLink(receipt, root: fixture.root)
        try await library.withValidatedDatabase { database in
            try database.validatedWrite { try $0.execute(sql: "CREATE TRIGGER synthetic_abort BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic fault'); END") }
        }
        #expect(try await handoff.reconcile().first?.state == .savedPendingRegistration)
        let empty = try await library.withValidatedDatabase { database in
            try database.validatedRead { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM logical_recordings") == 0
                    && Int.fetchOne(db, sql: "SELECT count(*) FROM local_copies") == 0
                    && Int.fetchOne(db, sql: "SELECT count(*) FROM registration_operations") == 0
            }
        }
        #expect(empty)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)) == fixture.bytes)
        let destination = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        let moved = fixture.sandbox.appendingPathComponent("temporarily-moved-pending-copy.ogg")
        try FileManager.default.moveItem(at: destination, to: moved)
        #expect(try await handoff.reconcile().first?.state == .savedPendingRegistration)
        #expect(try Data(contentsOf: moved) == fixture.bytes)
        try FileManager.default.moveItem(at: moved, to: destination)
        try await library.withValidatedDatabase { database in
            try database.validatedWrite { try $0.execute(sql: "DROP TRIGGER synthetic_abort") }
        }
        #expect(try await handoff.reconcile().first?.state == .registered)
        #expect(try await handoff.reconcile().count == 1)
        await library.close()
    }

    @Test func onlyReceiptBoundTwoNamesAreAllowedAndUnownedThirdAliasIsPreservedForReview() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = storageIntent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt); try storageLink(receipt, root: fixture.root)
        let registration = CompleteCopyRegistration(operationID: intent.operationID, attemptID: intent.attemptID,
            recordingID: intent.recordingID, source: intent.source, copy: receipt.proposedCopy, title: intent.title)
        // Ordinary C1 callers do not receive the receipt-bound two-name exception.
        await #expect(throws: StoreIssue.invalidCompleteFile) { _ = try await library.registerCompleteCopy(registration) }
        let alias = fixture.root.location.appendingPathComponent("audio/unowned-synthetic-alias.ogg")
        try FileManager.default.linkItem(at: fixture.root.location.appendingPathComponent(receipt.part.value), to: alias)
        #expect(try await handoff.reconcile().first?.state == .pendingReview)
        #expect(try await library.registration(for: intent.operationID) == nil)
        #expect(try Data(contentsOf: alias) == fixture.bytes)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(receipt.part.value)) == fixture.bytes)
        await library.close()
    }

    @Test func committedOperationIsResolvedBeforeLaterFileHealthAndNeverDowngraded() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = storageIntent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt); try storageLink(receipt, root: fixture.root)
        let part = fixture.root.location.appendingPathComponent(receipt.part.value)
        // Explicit synthetic storage state: the publisher finished unlink, SQL
        // committed, but its handoff completion was never acknowledged. This is
        // not a claimed real producer kill or a C6 cleanup implementation.
        try FileManager.default.removeItem(at: part)
        let request = CompleteCopyRegistration(operationID: intent.operationID, attemptID: intent.attemptID,
            recordingID: intent.recordingID, source: intent.source, copy: receipt.proposedCopy, title: intent.title)
        let committed = try await library.registerCompleteCopy(request)
        let preserved = fixture.sandbox.appendingPathComponent("externally-moved-synthetic-copy.ogg")
        try FileManager.default.moveItem(at: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value), to: preserved)
        #expect(try await handoff.resolution(for: intent.operationID)?.registered == committed)
        let first = try await handoff.reconcile(), second = try await handoff.reconcile()
        #expect(first.first?.state == .registered && second.first?.state == .registered)
        #expect(first.first?.registered == committed && first.first?.recovered == true)
        #expect(try Data(contentsOf: preserved) == fixture.bytes)
        await library.close()
    }

    @Test func replacementPreservesExistingTitleAndMissingCopyHistory() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await storageRegisterOriginal(fixture, library: library)
        let original = fixture.registration, key = original.recordingID.rawValue.uuidString.lowercased()
        // Model a field edit while the transfer is pending, without adding C3's
        // future public title-edit API in this ticket.
        try await library.withValidatedDatabase { database in
            try database.validatedWrite { try $0.execute(sql: "UPDATE logical_recordings SET title=? WHERE recording_id=?", arguments: ["synthetic-current-title",key]) }
        }
        try FileManager.default.removeItem(at: fixture.root.location.appendingPathComponent(original.copy.relativePath.value))
        let intent = storageIntent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent,
            disposition: .replaceConfirmedUnusable(recordingID: original.recordingID, previousCopyID: original.copy.id, reason: .missing))
        try await handoff.persistValidatedReceipt(receipt); try storageLink(receipt, root: fixture.root)
        let value = try #require(try await handoff.reconcile().first?.registered)
        #expect(value.registration.recordingID == original.recordingID)
        #expect(value.registration.title == "synthetic-current-title")
        #expect(value.registration.copy.id == receipt.proposedCopy.id)
        let counts = try await library.withValidatedDatabase { database in
            try database.validatedRead { db in
                [try Int.fetchOne(db, sql: "SELECT count(*) FROM logical_recordings") ?? -1,
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM local_copies") ?? -1]
            }
        }
        #expect(counts == [1,2])
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await reopened.recording(original.recordingID)?.registration.title == "synthetic-current-title")
        await reopened.close()
    }

    @Test func uniqueVerifiedReuseKeepsOriginalAndAttributedPartWithoutInventingNewRecording() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await storageRegisterOriginal(fixture, library: library)
        let original = fixture.registration, intent = storageIntent(fixture)
        let handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        let receipt = try storageReceipt(fixture, intent: intent,
            disposition: .reuseVerifiedOriginal(recordingID: original.recordingID, copy: original.copy))
        try await handoff.persistValidatedReceipt(receipt)
        let result = try #require(try await handoff.reconcile().first?.registered)
        #expect(result.registration.copy == original.copy && result.registration.recordingID == original.recordingID)
        #expect(result.registration.title == original.title)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(receipt.part.value)) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        #expect(try await library.recording(intent.recordingID) == nil)
        await library.close()
    }

    @Test(arguments: [DownloadRegistrationMode.ordinary, .manualRetry, .forcedDownload])
    func uniqueSameSourceContentRequiresExplicitDispositionButAnotherSourceRemainsIndependent(mode: DownloadRegistrationMode) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await storageRegisterOriginal(fixture, library: library)
        let handoff = DownloadRegistrationHandoff(library: library), duplicate = storageIntent(fixture, mode: mode)
        try await handoff.persistIntent(duplicate)
        let unapproved = try storageReceipt(fixture, intent: duplicate)
        await #expect(throws: StoreIssue.operationConflict) { try await handoff.persistValidatedReceipt(unapproved) }
        let old = fixture.registration.source
        let other = RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-C1-OTHER", originalName: old.originalName,
                                    recordedTime: old.recordedTime, byteCount: old.byteCount)
        let independent = storageIntent(fixture, source: other, mode: mode)
        try await handoff.persistIntent(independent)
        let receipt = try storageReceipt(fixture, intent: independent)
        try await handoff.persistValidatedReceipt(receipt); try storageLink(receipt, root: fixture.root)
        let results = try await handoff.reconcile()
        #expect(results.first { $0.operationID == independent.operationID }?.state == .registered)
        #expect(try await library.recording(independent.recordingID)?.registration.source.verifiedSerial == other.verifiedSerial)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(unapproved.part.value)) == fixture.bytes)
        await library.close()
    }
}
#endif
