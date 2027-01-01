#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

// A database can be physically sound while its migration records are wrong.
// Expectations come from the C1 registration contract and from what open()
// already refuses, not from the classifier under test.
@Suite(.storeExecutor) struct C7MetadataClassificationTests {
    private func expectUnrecognizedAndUntouched(_ fixture: C5RetentionFixture, openIssue: StoreIssue) async throws {
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .unrecognizedSchema)
        #expect(!report.writable)
        #expect(report.steps == [.keepFolderUnchanged, .updateApplication])
        // Independent of the report: the real entry points already refuse.
        let opened = await c7OpenIssue(fixture)
        #expect(opened == openIssue)
        let restored = await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) }
        #expect(restored == .operationConflict)
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }

    @Test(arguments: ["seedIdentifier", "seedOwner", "seedChecksum", "seedSequence", "emptyLedger", "onlyC2Row"])
    func alteredOrMissingAppliedSeedIsNotReportedUsable(fault: String) async throws {
        let fixture = try await c7UpgradedLibrary()
        let statement: String, openIssue: StoreIssue
        switch fault {
        case "seedIdentifier":
            statement = "UPDATE business_migrations SET identifier='synthetic.wrong.seed' WHERE sequence=1"; openIssue = .operationConflict
        case "seedOwner":
            statement = "UPDATE business_migrations SET owner='Synthetic' WHERE sequence=1"; openIssue = .operationConflict
        case "seedChecksum":
            statement = "UPDATE business_migrations SET checksum='\(String(repeating: "d", count: 64))' WHERE sequence=1"; openIssue = .operationConflict
        case "seedSequence":
            statement = "UPDATE business_migrations SET sequence=0 WHERE sequence=1"; openIssue = .storageUnavailable
        case "emptyLedger":
            statement = "DELETE FROM business_migrations"; openIssue = .storageUnavailable
        default:
            statement = "DELETE FROM business_migrations WHERE sequence IN (1,3)"; openIssue = .storageUnavailable
        }
        try await c7EditIntact(fixture, statement)
        try await expectUnrecognizedAndUntouched(fixture, openIssue: openIssue)
    }

    @Test(arguments: [false, true], ["missing", "owner", "sequence"])
    func alteredOrMissingC1DeclarationIsNotReportedUsable(upgraded: Bool, fault: String) async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        if upgraded { try await c7Upgrade(fixture) }
        let row = "WHERE identifier='c1.initial.v1'"
        let statement = switch fault {
        case "missing": "DELETE FROM migration_registrations \(row)"
        case "owner": "UPDATE migration_registrations SET owner='Synthetic' \(row)"
        default: "UPDATE migration_registrations SET sequence=9 \(row)"
        }
        try await c7EditIntact(fixture, statement)
        try await expectUnrecognizedAndUntouched(fixture, openIssue: .storageUnavailable)
    }

    // Control: these rows were already compared with the known catalog.
    @Test(arguments: ["gapAtC2", "missingSeedRow", "c2Owner", "c2Checksum", "c5Identifier"])
    func alteredLaterLedgerRowsStayUnrecognized(fault: String) async throws {
        let fixture = try await c7UpgradedLibrary()
        let statement: String, openIssue: StoreIssue
        switch fault {
        case "gapAtC2": statement = "DELETE FROM business_migrations WHERE sequence=2"; openIssue = .storageUnavailable
        case "missingSeedRow": statement = "DELETE FROM business_migrations WHERE sequence=1"; openIssue = .storageUnavailable
        case "c2Owner": statement = "UPDATE business_migrations SET owner='Synthetic' WHERE sequence=2"; openIssue = .operationConflict
        case "c2Checksum":
            statement = "UPDATE business_migrations SET checksum='\(String(repeating: "d", count: 64))' WHERE sequence=2"; openIssue = .operationConflict
        default: statement = "UPDATE business_migrations SET identifier='synthetic.wrong.c5' WHERE sequence=3"; openIssue = .operationConflict
        }
        try await c7EditIntact(fixture, statement)
        try await expectUnrecognizedAndUntouched(fixture, openIssue: openIssue)
    }

    // Control: real histories at each installed stage remain usable.
    @Test(arguments: [1, 2, 3])
    func validInstalledHistoriesStayUsable(stage: Int) async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture, withC2: stage == 2)
        if stage == 3 { try await c7Upgrade(fixture) }
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == (stage == 3 ? .ready : .upgradeAvailable))
        #expect(report.writable && report.steps == [.openLibrary])
        let opened = await c7OpenIssue(fixture)
        #expect(opened == nil)
        let after = try C7Untouched(fixture)
        #expect(after == before)
        try await c7Upgrade(fixture)
        let upgraded = await LibraryRecovery.inspect(fixture.root)
        #expect(upgraded.condition == .ready)
        #expect(try await fixture.facts() == fixture.expectedFacts)
    }

    // Control: other refusals keep their own meaning. The first case also has a
    // missing C1 declaration, which must not hide that the format is newer.
    @Test(arguments: ["newerFormat", "newerHeader", "newerLedger", "damagedLedger", "otherLibrary"])
    func newerDamagedAndForeignLibrariesStayDistinct(fault: String) async throws {
        let fixture = try await c7UpgradedLibrary()
        let condition: LibraryCondition, openIssue: StoreIssue
        switch fault {
        case "newerFormat":
            try await c7EditIntact(fixture, "DELETE FROM migration_registrations WHERE identifier='c1.initial.v1'; PRAGMA user_version=2")
            condition = .futureVersion; openIssue = .unsupportedVersion
        case "newerHeader":
            try await c7EditIntact(fixture, "UPDATE library_header SET schema_version=2")
            condition = .futureVersion; openIssue = .unsupportedVersion
        case "newerLedger":
            try await c7EditIntact(fixture, "INSERT INTO business_migrations VALUES('synthetic.unknown','Synthetic',4,'\(String(repeating: "b", count: 64))')")
            condition = .futureVersion; openIssue = .unsupportedVersion
        case "damagedLedger":
            try await fixture.damagePage(of: "business_migrations")
            condition = .damaged; openIssue = .storageUnavailable
        default:
            try await c7EditIntact(fixture, "UPDATE library_header SET library_id='\(UUID().uuidString.lowercased())'")
            condition = .identityMismatch; openIssue = .rootIdentityMismatch
        }
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == condition)
        #expect(!report.writable)
        let opened = await c7OpenIssue(fixture)
        #expect(opened == openIssue)
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }

    // Backup 1 is the valid C1 backup made by the real upgrade. Backup 2 holds
    // the altered state. The live database is then damaged so restore is allowed.
    private func expectBackupRefused(_ statement: String) async throws {
        let fixture = try await c7UpgradedLibrary()
        try await c7EditIntact(fixture, statement)
        let captured = try c7CaptureCurrentState(fixture)
        try #require(captured.number == 2)
        try fixture.overwrite(0, Data(repeating: 0xA5, count: 4096))
        let damaged = await LibraryRecovery.inspect(fixture.root)
        try #require(damaged.condition == .damaged)
        let before = try C7Untouched(fixture)
        let refused = await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 2) }
        #expect(refused == .unsupportedVersion)
        // No evidence copy, no emptied or replaced destination, same backups.
        let after = try C7Untouched(fixture)
        #expect(after == before)
        guard refused != nil else { return }
        // The refusal must not block the valid backup.
        let receipt = try await LibraryRecovery.restore(fixture.root, backup: 1)
        #expect(receipt.restored == LibraryBackupReference(number: 1, appliedSequence: 1, recordingCount: 1))
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    @Test(arguments: ["UPDATE business_migrations SET checksum='wrong' WHERE sequence=1", "DELETE FROM business_migrations",
                      "DELETE FROM migration_registrations WHERE identifier='c1.initial.v1'"])
    func backupWithAlteredC1RegistrationIsNotRestored(statement: String) async throws {
        try await expectBackupRefused(statement)
    }

    // Control: newer or already recognized-as-wrong backups were refused before.
    @Test(arguments: ["PRAGMA user_version=2", "UPDATE library_header SET schema_version=2",
                      "INSERT INTO business_migrations VALUES('synthetic.unknown','Synthetic',4,'unknown')",
                      "UPDATE business_migrations SET checksum='wrong' WHERE sequence=2"])
    func newerOrUnknownBackupStaysRefused(statement: String) async throws {
        try await expectBackupRefused(statement)
    }
}
#endif
