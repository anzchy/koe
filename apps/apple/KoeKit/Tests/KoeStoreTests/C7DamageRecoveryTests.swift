#if os(macOS)
import Foundation
import GRDB
import Testing
@testable import KoeStore

private struct C7Injected: Error {}

@Suite(.storeExecutor) struct C7DamageRecoveryTests {
    private func upgraded() async throws -> C5RetentionFixture {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        try await c7Upgrade(fixture)
        return fixture
    }
    private func damage(_ fixture: C5RetentionFixture, _ kind: String) async throws {
        switch kind {
        case "header": try fixture.overwrite(0, Data(repeating: 0xA5, count: 4096))
        case "page": try await fixture.damagePage(of: "source_candidate_metadata")
        case "table": try await fixture.damagePage(of: "logical_recordings")
        case "truncated":
            let file = try FileHandle(forWritingTo: fixture.layout.databaseLocation)
            try file.truncate(atOffset: 6000); try file.close()
        default: // "emptied": where an interrupted restore can stop
            let file = try FileHandle(forWritingTo: fixture.layout.databaseLocation)
            try file.truncate(atOffset: 0); try file.close()
        }
    }

    @Test(arguments: ["format", "header", "business"])
    func futureVersionsAreReportedAndNothingIsWritten(kind: String) async throws {
        let fixture = try await upgraded()
        switch kind {
        case "format": try await fixture.edit("PRAGMA user_version=2")
        case "header": try await fixture.edit("UPDATE library_header SET schema_version=2")
        default: try await fixture.edit("INSERT INTO business_migrations VALUES('synthetic.unknown','Synthetic',4,'\(String(repeating: "b", count: 64))')")
        }
        let before = try Data(contentsOf: fixture.layout.databaseLocation), names = fixture.names(fixture.state)
        #expect(await c7Issue { _ = try await KoeLibrary.open(.openExisting(fixture.root)) } == .unsupportedVersion)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == .futureVersion && !report.writable)
        #expect(report.steps == [.keepFolderUnchanged, .updateApplication])
        // A verified older backup exists, but it must not replace newer data.
        #expect(await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) } == .operationConflict)
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == before)
        #expect(fixture.names(fixture.state) == names)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    @Test(arguments: ["header", "page", "table", "truncated", "emptied"])
    func damagedLibraryIsPreservedThenRestoredFromItsVerifiedBackup(kind: String) async throws {
        let fixture = try await upgraded()
        try await damage(fixture, kind)
        let damaged = try Data(contentsOf: fixture.layout.databaseLocation), names = fixture.names(fixture.state)
        for _ in 0..<2 {
            let report = await LibraryRecovery.inspect(fixture.root)
            #expect(report.condition == .damaged && !report.writable)
            #expect(report.steps == [.keepFolderUnchanged, .restoreVerifiedBackup])
        }
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == damaged)
        #expect(fixture.names(fixture.state) == names)
        let receipt = try await LibraryRecovery.restore(fixture.root, backup: 1)
        #expect(receipt == LibraryRestoreReceipt(restored: .init(number: 1, appliedSequence: 1, recordingCount: 1), preservedDamagedNumber: 1))
        #expect(try Data(contentsOf: fixture.state.appendingPathComponent("damaged/damaged-000001.sqlite")) == damaged)
        #expect(try await fixture.sql("PRAGMA integrity_check") == "ok")
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
        // Restored to the old schema, so it upgrades again and other processes
        // can use it. A second restore of a healthy library is refused.
        try await c7Upgrade(fixture)
        let attempt = fixture.registration.attemptID
        #expect(try await fixture.run("writeExisting", record: fixture.linkedRecord(), attemptID: attempt).code == 0)
        #expect(try await fixture.run("queryExisting", attemptID: attempt).reply?.history?.record == fixture.linkedRecord())
        #expect(await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) } == .operationConflict)
    }

    @Test(arguments: [LibraryRestoreStep.damagedCopyPreserved, .destinationEmptied, .databaseReplaced])
    func interruptedRestoreCanBeRepeatedWithoutLosingAnything(at failing: LibraryRestoreStep) async throws {
        let fixture = try await upgraded()
        try await damage(fixture, "header")
        let damaged = try Data(contentsOf: fixture.layout.databaseLocation)
        #expect(await c7Issue { _ = try LibraryRecovery.restore(fixture.root, backup: 1) { if $0 == failing { throw C7Injected() } } } == .storageUnavailable)
        if failing != .databaseReplaced {
            #expect(await LibraryRecovery.inspect(fixture.root).condition == .damaged)
            _ = try await LibraryRecovery.restore(fixture.root, backup: 1)
        }
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.state.appendingPathComponent("damaged/damaged-000001.sqlite")) == damaged)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    @Test(arguments: ["backup", "manifest", "missing"])
    func unverifiableBackupIsNeitherOfferedNorRestored(fault: String) async throws {
        let fixture = try await upgraded()
        try await damage(fixture, "header")
        switch fault {
        case "backup":
            let file = try FileHandle(forWritingTo: fixture.backup(1)); try file.seek(toOffset: 5000); try file.write(contentsOf: Data([1, 2, 3])); try file.close()
        case "manifest": try Data("{".utf8).write(to: fixture.backups.appendingPathComponent("backup-000001.json"))
        default: try FileManager.default.removeItem(at: fixture.backup(1))
        }
        let before = try Data(contentsOf: fixture.layout.databaseLocation)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.verifiedBackups.isEmpty && report.steps == [.keepFolderUnchanged, .askForManualRecovery])
        #expect(await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) } != nil)
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == before)
        #expect(!fixture.names(fixture.state).contains("damaged"))
    }

    @Test func missingReplacedAndBusyLibrariesGetDistinctStepsAndNoNewFiles() async throws {
        let fixture = try C5RetentionFixture()
        #expect(await LibraryRecovery.inspect(fixture.root).condition == .missing)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
        try await c7OldLibrary(fixture)
        #expect(await LibraryRecovery.inspect(fixture.root).condition == .upgradeAvailable)
        let holder = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(await LibraryRecovery.inspect(fixture.root).condition == .inUse)
        #expect(await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) } == .writerBusy)
        await holder.close()
        let other = try ManagedLibraryRoot(location: fixture.root.location, libraryID: LibraryID())
        #expect(await LibraryRecovery.inspect(other).condition == .identityMismatch)
        // A replaced database file is a different object, never adopted.
        let saved = fixture.sandbox.appendingPathComponent("saved.sqlite")
        try FileManager.default.moveItem(at: fixture.layout.databaseLocation, to: saved)
        try FileManager.default.copyItem(at: saved, to: fixture.layout.databaseLocation)
        #expect(await LibraryRecovery.inspect(fixture.root).condition == .identityMismatch)
    }

    @Test func reportsCarryOnlyWhitelistedValues() async throws {
        let fixture = try await upgraded()
        try await damage(fixture, "page")
        let data = try JSONEncoder().encode(await LibraryRecovery.inspect(fixture.root))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["version", "condition", "verifiedBackups", "steps"])
        let backup = try #require((object["verifiedBackups"] as? [[String: Any]])?.first)
        #expect(Set(backup.keys) == ["number", "appliedSequence", "recordingCount"])
        let text = String(decoding: data, as: UTF8.self) + LibraryRepairStep.allCases.map(\.instruction).joined()
        let r = fixture.registration
        for secret in ["SYNTHETIC-C5-ALPHA", "synthetic-c5-entry", "synthetic-c5-title", "20260101000000", r.copy.sha256, fixture.sandbox.lastPathComponent,
                       "audio/", "sqlite", r.recordingID.rawValue.uuidString.lowercased()] {
            let absent = !text.lowercased().contains(secret.lowercased())
            #expect(absent)
        }
    }
}
#endif
