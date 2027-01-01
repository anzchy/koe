#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeStore

@Suite(.storeExecutor) struct C4MigrationActivationTests {
    @Test func publicPrepareExplicitlyInstallsFourTablesAndIsIdempotent() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'c4_task_%'") == 0)
        try await RetentionObservationStore(library: library).prepare()
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM business_migrations") == 3)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'c4_task_%'") == 0)
        let store = TaskJournalStore(library: library)
        try await store.prepare()
        let identifiers = try c4Database(fixture.root) { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM business_migrations ORDER BY sequence")
        }
        #expect(identifiers == ["c1.initial.v1", "c2.download-registration.v1", "c5.retention-observations.v1", "c4.task-journal.v1"])
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name LIKE 'c4_task_%'") == 4)
        #expect(try c4Count(fixture.root, "PRAGMA user_version") == 1)
        let installed = try c4Files(fixture.root)
        try await store.prepare()
        #expect(try c4Files(fixture.root) == installed)
        await library.close()
    }

    @Test func closeReopenPreservesRecordingBytesAndOldC2C5Operations() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let audio = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try fixture.bytes.write(to: audio, options: .withoutOverwriting)
        let registered = try await library.registerCompleteCopy(fixture.registration)
        let record = RetentionDownloadRecord(attemptID: fixture.registration.attemptID, download: .completeCopySaved,
            recordingID: fixture.registration.recordingID, copyID: fixture.registration.copy.id)
        try await RetentionObservationStore(library: library).recordDownload(record)
        try await TaskJournalStore(library: library).prepare()
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        try await TaskJournalStore(library: reopened).prepare()
        #expect(try await reopened.recording(fixture.registration.recordingID) == registered)
        #expect(try Data(contentsOf: audio) == fixture.bytes)
        let retention = RetentionObservationStore(library: reopened)
        #expect(try await retention.history(for: record.attemptID)?.record == record)
        let observation = RetentionObservation(stage: .afterReconnect, evidence: .completeComparablePresent)
        try await retention.appendObservation(observation, for: record.attemptID)
        #expect(try await retention.history(for: record.attemptID)?.observations == [observation])
        let original = c2Intent(fixture)
        let intent = DownloadRegistrationIntent(libraryID: original.libraryID, operationID: OperationID(),
            attemptID: AttemptID(), batchID: BatchID(), itemID: ItemID(), recordingID: RecordingID(),
            source: original.source, selection: original.selection, mode: .ordinary)
        let handoff = DownloadRegistrationHandoff(library: reopened)
        try await handoff.persistIntent(intent)
        #expect(try await handoff.resolution(for: intent.operationID)?.state == .intended)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM business_migrations") == 4)
        await reopened.close()
    }

    @Test func fieldCheckChecksumOwnerAndDeclarationDriftRefuseWrites() async throws {
        for fault in ["field", "check", "checksum", "owner", "declaration"] {
            let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
            try await TaskJournalStore(library: library).prepare()
            try c4Database(fixture.root) { db in
                switch fault {
                case "field": try db.execute(sql: "ALTER TABLE c4_task_batches ADD COLUMN unexpected TEXT")
                case "check":
                    let fetched = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='c4_task_checkpoints'")
                    let sql = try #require(fetched)
                    let changed = sql.replacingOccurrences(of: "CHECK(sequence>0)", with: "CHECK(sequence>=0)")
                    try #require(changed != sql)
                    try db.execute(sql: "DROP TABLE c4_task_checkpoints; " + changed)
                case "checksum": try db.execute(sql: "UPDATE business_migrations SET checksum='drift' WHERE sequence=4")
                case "owner": try db.execute(sql: "UPDATE business_migrations SET owner='Other' WHERE sequence=4")
                default: try db.execute(sql: "UPDATE migration_registrations SET owner='Other' WHERE sequence=4")
                }
            }
            let before = try c4Files(fixture.root)
            let issue = await c2Issue { try await TaskJournalStore(library: library).prepare() }
            #expect(issue == .storageUnavailable || issue == .operationConflict)
            #expect(try c4Files(fixture.root) == before)
            await library.close()
            do {
                let unexpected = try await KoeLibrary.open(.openExisting(fixture.root))
                await unexpected.close(); Issue.record("Drift must also reject an independent reopen")
            } catch { #expect(error is StoreIssue) }
        }
    }

    @Test func unknownFutureAndOrphanTablesOrLedgerRefuseActivation() async throws {
        for fault in ["future", "orphanTable", "orphanLedger", "missingDeclaration"] {
            let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
            if fault == "orphanTable" { try await RetentionObservationStore(library: library).prepare() }
            else { try await TaskJournalStore(library: library).prepare() }
            try c4Database(fixture.root) { db in
                switch fault {
                case "future":
                    try db.execute(sql: "INSERT INTO migration_registrations VALUES('future.v1','Future',5)")
                    try db.execute(sql: "INSERT INTO business_migrations VALUES('future.v1','Future',5,?)", arguments: [String(repeating: "a", count: 64)])
                case "orphanTable": try db.execute(sql: "CREATE TABLE c4_task_batches(batch_id TEXT PRIMARY KEY, library_id TEXT)")
                case "orphanLedger": try db.execute(sql: "DELETE FROM business_migrations WHERE sequence=4")
                default: try db.execute(sql: "DELETE FROM migration_registrations WHERE sequence=4")
                }
            }
            let before = try c4Files(fixture.root)
            let issue = await c2Issue { try await TaskJournalStore(library: library).prepare() }
            #expect(issue == .storageUnavailable || issue == .operationConflict || issue == .unsupportedVersion)
            #expect(try c4Files(fixture.root) == before)
            await library.close()
        }
    }

    @Test func appliedRowTriggerRollsBackDDLAndDeclarationAtomically() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await RetentionObservationStore(library: library).prepare()
        try c4Database(fixture.root) { db in
            try db.execute(sql: """
                CREATE TRIGGER c4_test_abort BEFORE INSERT ON business_migrations
                WHEN NEW.identifier='c4.task-journal.v1'
                BEGIN SELECT RAISE(ABORT,'synthetic C4 insertion fault'); END
                """)
        }
        let before = try c4Files(fixture.root)
        let issue = await c2Issue { try await TaskJournalStore(library: library).prepare() }
        #expect(issue == .storageUnavailable)
        #expect(try c4Files(fixture.root) == before)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'c4_task_%'") == 0)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM migration_registrations WHERE sequence=4") == 0)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM business_migrations") == 3)
        try c4Database(fixture.root) { try $0.execute(sql: "DROP TRIGGER c4_test_abort") }
        try await TaskJournalStore(library: library).prepare()
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM business_migrations") == 4)
        await library.close()
    }

    @Test func closedLibraryCannotImplicitlyReopenOrInstallC4() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = TaskJournalStore(library: library)
        await library.close()
        let before = try c4Files(fixture.root)
        let issue = await c2Issue { try await store.prepare() }
        #expect(issue == .closed)
        #expect(try c4Files(fixture.root) == before)
        #expect(try c4Count(fixture.root, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'c4_task_%'") == 0)
    }
}
#endif
