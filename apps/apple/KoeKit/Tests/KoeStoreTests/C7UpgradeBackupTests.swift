#if os(macOS)
import Foundation
import GRDB
import Testing
@testable import KoeStore

private struct C7Injected: Error {}

@Suite(.storeExecutor) struct C7UpgradeBackupTests {
    @Test(arguments: [false, true])
    func historicalLibraryUpgradesAfterAReadableBackupAndReopensInAnotherProcess(fromC2: Bool) async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture, withC2: fromC2)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        try await c7Upgrade(fixture)
        // The backup still has the old schema and the same facts.
        #expect(try await c7SQLite(fixture.backup(1), "PRAGMA integrity_check") == "ok")
        #expect(try await fixture.facts(at: fixture.backup(1)) == fixture.expectedFacts)
        if !fromC2 { #expect(try await c7Tables(fixture.backup(1)) == c7OldTables) }
        #expect(try await c7SQLite(fixture.backup(1), "SELECT count(*) FROM sqlite_master WHERE name='retention_download_facts'") == "0")
        #expect(await LibraryRecovery.inspect(fixture.root).verifiedBackups
            == [LibraryBackupReference(number: 1, appliedSequence: fromC2 ? 2 : 1, recordingCount: 1)])
        // The upgraded library keeps every fact and accepts the new schema's
        // writes from a separate process, which then reopens it again.
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try await fixture.sql("SELECT group_concat(identifier) FROM (SELECT identifier FROM business_migrations ORDER BY sequence)")
            == "c1.initial.v1,c2.download-registration.v1,c5.retention-observations.v1")
        let attempt = fixture.registration.attemptID
        let writer = try await fixture.run("writeExisting", record: fixture.linkedRecord(), attemptID: attempt)
        let reader = try await fixture.run("queryExisting", attemptID: attempt)
        #expect(writer.code == 0 && reader.code == 0 && reader.reply?.history?.record == fixture.linkedRecord())
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    @Test func failingMigrationRollsBackAndRetriesReuseTheSameBackup() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let before = try Data(contentsOf: fixture.layout.databaseLocation)
        let failing = LibraryDatabase.businessMigrations + [c7Step { db in
            try db.execute(sql: "CREATE TABLE synthetic_half(value)"); throw C7Injected()
        }]
        for _ in 0..<3 { #expect(await c7Issue { try await c7Upgrade(fixture, catalog: failing) } == .storageUnavailable) }
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == before)
        #expect(try await c7Tables(fixture.layout.databaseLocation) == c7OldTables)
        #expect(fixture.names(fixture.backups) == ["backup-000001.json", "backup-000001.sqlite"])
        #expect(try await fixture.facts(at: fixture.backup(1)) == fixture.expectedFacts)
        try await c7Upgrade(fixture)
        #expect(await LibraryRecovery.inspect(fixture.root).condition == .ready)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    @Test(arguments: ["UPDATE logical_recordings SET title='changed'", "UPDATE local_copies SET relative_path='audio/other.ogg'",
                      "ALTER TABLE logical_recordings DROP COLUMN title"])
    func migrationThatAltersRecordedFactsIsRolledBack(statement: String) async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let catalog = LibraryDatabase.businessMigrations + [c7Step { try $0.execute(sql: statement) }]
        #expect(await c7Issue { try await c7Upgrade(fixture, catalog: catalog) } == .storageUnavailable)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try await c7Tables(fixture.layout.databaseLocation) == c7OldTables)
    }
    @Test func migrationThatOnlyAddsColumnsAndRowsIsAccepted() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let catalog = LibraryDatabase.businessMigrations + [c7Step {
            try $0.execute(sql: "ALTER TABLE logical_recordings ADD COLUMN note TEXT DEFAULT 'x'; CREATE TABLE synthetic_new(value); INSERT INTO synthetic_new VALUES(1)")
        }]
        try await c7Upgrade(fixture, catalog: catalog)
        #expect(try await fixture.sql("SELECT note FROM logical_recordings") == "x")
        #expect(try await fixture.facts() == fixture.expectedFacts)
    }

    @Test(arguments: ["file", "symlink", "denied", "copied", "verified"])
    func noMigrationStatementRunsWithoutAPublishedBackup(fault: String) async throws {
        let fixture = try C5RetentionFixture(), files = FileManager.default
        try await c7OldLibrary(fixture)
        let outside = fixture.sandbox.appendingPathComponent("outside")
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
        switch fault {
        case "file": try Data("keep".utf8).write(to: fixture.backups)
        case "symlink": try files.createSymbolicLink(at: fixture.backups, withDestinationURL: outside)
        case "denied": try files.createDirectory(at: fixture.backups, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        default: break
        }
        let before = try Data(contentsOf: fixture.layout.databaseLocation)
        let issue = await c7Issue {
            try await c7Upgrade(fixture) { step in
                if (step == .backupCopied && fault == "copied") || (step == .backupVerified && fault == "verified") { throw C7Injected() }
            }
        }
        #expect(issue == (fault == "symlink" ? .linkedObject : .storageUnavailable))
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == before)
        #expect(fixture.names(outside).isEmpty)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
        if fault == "copied" { #expect(fixture.names(fixture.backups).isEmpty) }
        // Once published, a backup survives whatever fails next.
        if fault == "verified" { #expect(await LibraryRecovery.inspect(fixture.root).verifiedBackups.count == 1) }
    }

    @Test func failureAfterCommitLeavesTheUpgradedLibraryAndItsBackup() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        #expect(await c7Issue { try await c7Upgrade(fixture) { if $0 == .migrationCommitted { throw C7Injected() } } } == .storageUnavailable)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .ready && report.verifiedBackups.count == 1)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try await fixture.facts(at: fixture.backup(1)) == fixture.expectedFacts)
    }

    @Test func emptyOrCurrentLibraryCreatesNoBackup() async throws {
        let fixture = try C5RetentionFixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        for _ in 0..<2 { try await library.withValidatedDatabase { try $0.upgradeBusinessMigrations(LibraryDatabase.businessMigrations) } }
        try await fixture.seed(library)
        try await library.withValidatedDatabase { try $0.upgradeBusinessMigrations(LibraryDatabase.businessMigrations) }
        await library.close()
        #expect(fixture.names(fixture.state) == ["library-id.json", "library.sqlite", "writer.lock"])
    }

    // Probe with a control: with committed pages still in the WAL, a copy of
    // the main file loses the row that the online backup keeps.
    @Test func onlineBackupKeepsCommittedWALRowsThatARawFileCopyLoses() async throws {
        let fixture = try C5RetentionFixture()
        let live = fixture.sandbox.appendingPathComponent("live.sqlite"), raw = fixture.sandbox.appendingPathComponent("raw.sqlite")
        let backup = fixture.sandbox.appendingPathComponent("backup.sqlite")
        func makeCopies() throws { // synchronous, so GRDB keeps its synchronous calls
            let queue = try DatabaseQueue(path: live.path)
            try queue.writeWithoutTransaction { db in
                _ = try String.fetchOne(db, sql: "PRAGMA journal_mode=WAL")
                try db.execute(sql: "PRAGMA wal_autocheckpoint=0; CREATE TABLE facts(value); INSERT INTO facts VALUES('first'); PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO facts VALUES('second')")
            }
            try FileManager.default.copyItem(at: live, to: raw)
            try queue.read { try LibraryBackupVault.copyConsistently($0, to: backup.path) }
            try queue.close()
        }
        try makeCopies()
        #expect(try await c7SQLite(raw, "SELECT group_concat(value) FROM facts", readOnly: false) == "first")
        #expect(try await c7SQLite(backup, "SELECT group_concat(value) FROM facts", readOnly: false) == "first,second")
    }
}
#endif
