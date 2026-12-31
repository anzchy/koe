#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

private let c7UnsupportedStates = [
    "UPDATE business_migrations SET checksum='wrong' WHERE sequence=1",
    "DELETE FROM migration_registrations WHERE identifier='c1.initial.v1'",
    "PRAGMA user_version=2",
    "INSERT INTO business_migrations VALUES('synthetic.unknown','Synthetic',4,'unknown')"]

// A report may only suggest a restore that restore() will accept.
@Suite(.storeExecutor) struct C7RecoveryEligibilityTests {
    private func inode(_ fixture: C5RetentionFixture) throws -> Int {
        let value = try FileManager.default.attributesOfItem(atPath: fixture.layout.databaseLocation.path)[.systemFileNumber] as? Int
        return try #require(value)
    }
    private func damage(_ fixture: C5RetentionFixture) throws {
        try fixture.overwrite(0, Data(repeating: 0xA5, count: 4096))
    }

    @Test(arguments: c7UnsupportedStates)
    func onlyUnsupportedBackupIsKeptButNotOffered(statement: String) async throws {
        // Upgraded while still empty, so the real upgrade made no backup.
        let fixture = try C5RetentionFixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        try await RetentionObservationStore(library: library).prepare()
        try await fixture.seed(library)
        await library.close()
        try await c7EditIntact(fixture, statement)
        let captured = try c7CaptureCurrentState(fixture)
        try #require(captured.number == 1)
        try damage(fixture)
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .damaged)
        #expect(report.verifiedBackups.isEmpty)
        #expect(report.steps == [.keepFolderUnchanged, .askForManualRecovery])
        let refused = await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) }
        #expect(refused == .unsupportedVersion)
        let after = try C7Untouched(fixture)
        #expect(after == before)
        #expect(after.backups.count == 2) // database copy and its manifest
    }

    @Test(arguments: c7UnsupportedStates)
    func validBackupIsStillOfferedNextToAnUnsupportedOne(statement: String) async throws {
        let fixture = try await c7UpgradedLibrary()
        try await c7EditIntact(fixture, statement)
        let captured = try c7CaptureCurrentState(fixture)
        try #require(captured.number == 2)
        try damage(fixture)
        let before = try C7Untouched(fixture), object = try inode(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        let valid = LibraryBackupReference(number: 1, appliedSequence: 1, recordingCount: 1)
        #expect(report.condition == .damaged)
        #expect(report.verifiedBackups == [valid])
        #expect(report.steps == [.keepFolderUnchanged, .restoreVerifiedBackup])
        let inspected = try C7Untouched(fixture)
        #expect(inspected == before)
        let receipt = try await LibraryRecovery.restore(fixture.root, backup: 1)
        #expect(receipt.restored == valid)
        let after = try C7Untouched(fixture), restoredObject = try inode(fixture)
        #expect(after.backups == before.backups && after.audio == before.audio && after.identity == before.identity)
        #expect(restoredObject == object)
        #expect(try await fixture.facts() == fixture.expectedFacts)
    }

    @Test(arguments: [1, 2])
    func validBackupsFromBothSchemaStagesAreOfferedAndRestorable(number: Int) async throws {
        let fixture = try await c7UpgradedLibrary()
        let captured = try c7CaptureCurrentState(fixture)
        try #require(captured.number == 2)
        try damage(fixture)
        let object = try inode(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.verifiedBackups == [LibraryBackupReference(number: 2, appliedSequence: 3, recordingCount: 1),
                                           LibraryBackupReference(number: 1, appliedSequence: 1, recordingCount: 1)])
        let receipt = try await LibraryRecovery.restore(fixture.root, backup: number)
        #expect(receipt.restored.number == number)
        let restored = await LibraryRecovery.inspect(fixture.root)
        #expect(restored.condition == (number == 2 ? .ready : .upgradeAvailable))
        let restoredObject = try inode(fixture)
        #expect(restoredObject == object)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    // A ledger without the expected columns must be reported, not trapped on.
    @Test func ledgerWithMissingColumnsIsUnrecognized() async throws {
        let fixture = try await c7UpgradedLibrary()
        try await c7EditIntact(fixture, "DROP TABLE business_migrations; CREATE TABLE business_migrations(identifier TEXT, sequence INTEGER); INSERT INTO business_migrations VALUES('c1.initial.v1',1)")
        let before = try C7Untouched(fixture)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .unrecognizedSchema && !report.writable)
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }
}
#endif
