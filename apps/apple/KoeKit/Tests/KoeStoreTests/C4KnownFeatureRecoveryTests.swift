#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

// C4 is known to this version but optional: only its own prepare() installs it.
// Every library here is upgraded through the public feature entry points.
@Suite(.storeExecutor) struct C4KnownFeatureRecoveryTests {
    private let c5Ledger = "c1.initial.v1,c2.download-registration.v1,c5.retention-observations.v1"
    private var c4Ledger: String { c5Ledger + ",c4.task-journal.v1" }

    private func prepareC5(_ fixture: C5RetentionFixture) async throws {
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        do { try await RetentionObservationStore(library: library).prepare() }
        catch { await library.close(); throw error }
        await library.close()
    }
    private func activateC4(_ fixture: C5RetentionFixture) async throws {
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        do { try await TaskJournalStore(library: library).prepare() }
        catch { await library.close(); throw error }
        await library.close()
    }
    // Stage 1 is C1 only, 2 adds C2, 3 adds C5. All hold one real recording.
    private func library(stage: Int) async throws -> C5RetentionFixture {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture, withC2: stage == 2)
        if stage == 3 { try await prepareC5(fixture) }
        return fixture
    }
    private func ledger(_ fixture: C5RetentionFixture) async throws -> String {
        try await fixture.sql("""
            SELECT group_concat(identifier) FROM
                (SELECT identifier FROM business_migrations ORDER BY sequence)
            """)
    }
    private func c4Tables(_ database: URL) async throws -> String {
        try await c7SQLite(database, """
            SELECT count(*) FROM sqlite_master WHERE type='table' AND name LIKE 'c4_task_%'
            """)
    }
    private func damage(_ fixture: C5RetentionFixture) throws {
        try fixture.overwrite(0, Data(repeating: 0xA5, count: 4096))
    }

    @Test(arguments: [1, 2, 3])
    func activatedC4IsReadyAfterReopen(stage: Int) async throws {
        let fixture = try await library(stage: stage)
        try await activateC4(fixture)
        // The newest backup is the state just before C4, read by another SQLite.
        let number = stage == 3 ? 2 : 1, saved = fixture.backup(number)
        #expect(try await c7SQLite(saved, "PRAGMA integrity_check") == "ok")
        #expect(try await c4Tables(saved) == "0")
        #expect(try await fixture.facts(at: saved) == fixture.expectedFacts)
        // An independent reopen and the shorter C5 entry point both accept C4.
        try await prepareC5(fixture)
        #expect(try await ledger(fixture) == c4Ledger)
        #expect(try await c4Tables(fixture.layout.databaseLocation) == "4")
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .ready)
        #expect(report.writable && report.steps == [.openLibrary])
        var expected = [LibraryBackupReference(number: number, appliedSequence: UInt32(stage),
                                               recordingCount: 1)]
        if stage == 3 { expected.append(.init(number: 1, appliedSequence: 1, recordingCount: 1)) }
        #expect(report.verifiedBackups == expected)
        let after = try C7Untouched(fixture)
        #expect(after == before)
        #expect(try await fixture.facts() == fixture.expectedFacts)
    }

    // Backup 3 already contains C4; backup 2 is the C5 state just before it.
    @Test(arguments: [2, 3])
    func backupsFromBothSidesOfC4AreOfferedAndRestored(number: Int) async throws {
        let fixture = try await library(stage: 3)
        try await activateC4(fixture)
        let captured = try c7CaptureCurrentState(fixture)
        let current = LibraryBackupReference(number: 3, appliedSequence: 4, recordingCount: 1)
        try #require(captured == current)
        try damage(fixture)
        let damaged = await LibraryRecovery.inspect(fixture.root)
        #expect(damaged.condition == .damaged)
        #expect(damaged.verifiedBackups.map(\.number) == [3, 2, 1])
        let receipt = try await LibraryRecovery.restore(fixture.root, backup: number)
        #expect(receipt.restored.number == number)
        #expect(try await ledger(fixture) == (number == 3 ? c4Ledger : c5Ledger))
        let restored = await LibraryRecovery.inspect(fixture.root)
        #expect(restored.condition == .ready)
        let opened = await c7OpenIssue(fixture)
        #expect(opened == nil)
        // Opening does not install C4 into the older backup; prepare() does.
        #expect(try await c4Tables(fixture.layout.databaseLocation) == (number == 3 ? "4" : "0"))
        try await activateC4(fixture)
        #expect(try await ledger(fixture) == c4Ledger)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    // Control: C4 is neither required for ready nor installed as a side effect.
    @Test(arguments: [1, 2, 3])
    func olderPrefixKeepsItsMeaningAndNeverGainsC4(stage: Int) async throws {
        let fixture = try await library(stage: stage)
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == (stage == 3 ? .ready : .upgradeAvailable))
        let opened = await c7OpenIssue(fixture)
        #expect(opened == nil)
        let after = try C7Untouched(fixture)
        #expect(after == before)
        try await prepareC5(fixture)
        let upgraded = await LibraryRecovery.inspect(fixture.root)
        #expect(upgraded.condition == .ready)
        #expect(try await ledger(fixture) == c5Ledger)
        #expect(try await c4Tables(fixture.layout.databaseLocation) == "0")
    }

    // Control: an installed C4 row never excuses a schema that fails its check.
    @Test(arguments: ["future", "column", "table", "checksum", "ledger", "page", "identity"])
    func alteredC4LibraryIsNotReportedUsable(fault: String) async throws {
        let fixture = try await library(stage: 3)
        try await activateC4(fixture)
        var condition = LibraryCondition.unrecognizedSchema
        var openIssue = StoreIssue.storageUnavailable
        switch fault {
        case "future":
            try await c7EditIntact(fixture, futureRows)
            condition = .futureVersion; openIssue = .unsupportedVersion
        case "column":
            try await c7EditIntact(fixture, "ALTER TABLE c4_task_batches ADD COLUMN unexpected TEXT")
        case "table":
            try await c7EditIntact(fixture, "DROP TABLE c4_task_checkpoints")
        case "checksum":
            try await c7EditIntact(fixture, wrongChecksum)
            openIssue = .operationConflict
        case "ledger":
            try await c7EditIntact(fixture, "DELETE FROM business_migrations WHERE sequence=4")
        case "page":
            try await fixture.damagePage(of: "c4_task_batches")
            condition = .damaged
        default:
            let other = UUID().uuidString.lowercased()
            try await c7EditIntact(fixture, "UPDATE library_header SET library_id='\(other)'")
            condition = .identityMismatch; openIssue = .rootIdentityMismatch
        }
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == condition)
        #expect(!report.writable)
        let opened = await c7OpenIssue(fixture)
        #expect(opened == openIssue)
        if condition != .damaged {
            let refused = await c7Issue {
                _ = try await LibraryRecovery.restore(fixture.root, backup: 2)
            }
            #expect(refused == .operationConflict)
        }
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }

    // Control: a verified copy of such a state is kept but never offered.
    @Test(arguments: [false, true])
    func alteredC4BackupIsNeitherOfferedNorRestored(future: Bool) async throws {
        let fixture = try await library(stage: 3)
        try await activateC4(fixture)
        try await c7EditIntact(fixture, future ? futureRows : wrongChecksum)
        let captured = try c7CaptureCurrentState(fixture)
        try #require(captured.number == 3)
        try damage(fixture)
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .damaged)
        #expect(report.verifiedBackups.map(\.number) == [2, 1])
        let refused = await c7Issue {
            _ = try await LibraryRecovery.restore(fixture.root, backup: 3)
        }
        #expect(refused == .unsupportedVersion)
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }

    private var futureRows: String {
        let checksum = String(repeating: "b", count: 64)
        return """
            INSERT INTO migration_registrations VALUES('synthetic.future','Synthetic',5);
            INSERT INTO business_migrations VALUES('synthetic.future','Synthetic',5,'\(checksum)')
            """
    }
    private var wrongChecksum: String {
        let checksum = String(repeating: "d", count: 64)
        return "UPDATE business_migrations SET checksum='\(checksum)' WHERE sequence=4"
    }
}
#endif
