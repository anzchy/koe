#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

// Behaviour of the existing production entry points. These need the central
// hooks listed in the shared contract request.
@Suite(.storeExecutor) struct C7ProductionWiringTests {
    @Test func publicPrepareBacksUpAHistoricalLibraryBeforeUpgrading() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        try await RetentionObservationStore(library: library).prepare()
        await library.close()
        #expect(try await fixture.sql("SELECT count(*) FROM business_migrations") == "3")
        #expect(await LibraryRecovery.inspect(fixture.root).verifiedBackups == [LibraryBackupReference(number: 1, appliedSequence: 1, recordingCount: 1)])
    }
    @Test func upgradeInAnIndependentProcessAlsoLeavesAVerifiedBackup() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let writer = try await fixture.run("writeExisting", record: fixture.linkedRecord(), attemptID: fixture.registration.attemptID)
        #expect(writer.code == 0 && writer.reply?.history?.record == fixture.linkedRecord())
        #expect(await LibraryRecovery.inspect(fixture.root).verifiedBackups == [LibraryBackupReference(number: 1, appliedSequence: 1, recordingCount: 1)])
    }
    @Test func openingADamagedLibraryIsRefusedBeforeAnyWrite() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        try await fixture.damagePage(of: "source_candidate_metadata")
        let before = try Data(contentsOf: fixture.layout.databaseLocation)
        let issue = await c7Issue {
            let library = try await KoeLibrary.open(.openExisting(fixture.root))
            await library.close()
        }
        #expect(issue == .storageUnavailable)
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == before)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }
    @Test func damageFoundWhileOpenStopsLaterWritesThroughTheSameLibrary() async throws {
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        try await fixture.damagePage(of: "logical_recordings")
        #expect(await c7Issue { _ = try await library.recording(fixture.registration.recordingID) } == .storageUnavailable)
        let damaged = try Data(contentsOf: fixture.layout.databaseLocation)
        // This write touches only an undamaged table.
        let later = await c7Issue { try await library.registerMigrations([.init(identifier: "synthetic.c7.after-damage", owner: "Synthetic", sequence: 2)]) }
        #expect(later == .storageUnavailable)
        #expect(try Data(contentsOf: fixture.layout.databaseLocation) == damaged)
        await library.close()
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }
}
#endif
