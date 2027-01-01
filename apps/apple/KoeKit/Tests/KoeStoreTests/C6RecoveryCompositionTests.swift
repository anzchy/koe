#if os(macOS)
import Foundation
import CryptoKit
import Testing
import KoeDownload
@testable import KoeStore

// C6 local repair on top of C7: a damaged database stops repair, and restoring an
// older verified backup takes registrations back in time while audio/ stays as it
// is. Repair must neither delete what the older database no longer knows nor
// register a known file twice.
private struct CompositionSetup: Error {}

// Overwrites the root page of one table in place, as C7's own damage fixture does.
private func damage(_ fixture: PR46Fixture, table: String) async throws {
    let database = LibraryLayout(root: fixture.reference).databaseLocation
    guard let page = UInt64(try await c7SQLite(database, "SELECT rootpage FROM sqlite_master WHERE type='table' AND name='\(table)'")),
          let size = UInt64(try await c7SQLite(database, "PRAGMA page_size")), page > 1 else { throw CompositionSetup() }
    try overwrite(database, at: (page - 1) * size, Data(repeating: 0xFF, count: Int(size)))
    try overwrite(database, at: 24, Data([0x7F, 0, 0, 1])) // change counter: an open connection must read again
}
private func overwrite(_ url: URL, at offset: UInt64, _ data: Data) throws {
    let file = try FileHandle(forWritingTo: url); defer { try? file.close() }
    try file.seek(toOffset: offset); try file.write(contentsOf: data); try file.synchronize()
}
private func issue(_ body: () async throws -> Void) async -> StoreIssue? {
    do { try await body(); return nil } catch { return error as? StoreIssue }
}

@Suite(.storeExecutor) struct C6RecoveryCompositionTests {
    @Test func damageFoundWhileOpenStopsEveryRepairActionBeforeAnyFileChanges() async throws {
        let fixture = try await PR46Fixture.make(), residue = try await repairResidue(fixture), repair = LocalRepair(library: fixture.library)
        #expect(try await repair.inspect().items.map(\.action) == [.cleanRedundantTemporary]) // it would be removable
        let database = LibraryLayout(root: fixture.reference).databaseLocation, healthy = try Data(contentsOf: database)
        let left = RepairFiles(partials: 1, formals: 1, inodes: 1)

        try await damage(fixture, table: "download_registration_handoffs")
        #expect(await issue { _ = try await repair.cleanRedundantTemporary(residue.operation) } == .storageUnavailable)
        #expect(await issue { _ = try await repair.recheck() } == .storageUnavailable)
        #expect(await issue { _ = try await repair.inspect() } == .storageUnavailable)
        #expect(try repairFiles(fixture.audio) == left)
        #expect(try Data(contentsOf: residue.part) == fixture.bytes)
        await fixture.library.close()
        #expect(await LibraryRecovery.inspect(fixture.reference).condition == .damaged)

        // Control: only the damage held it back.
        try overwrite(database, at: 0, healthy)
        let reopened = try await KoeLibrary.open(.openExisting(fixture.reference))
        #expect(try await LocalRepair(library: reopened).cleanRedundantTemporary(residue.operation).outcome == .removed)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        await reopened.close(); await fixture.cleanup()
    }

    // The automatic pre-upgrade backup predates the whole download.
    @Test func filesNewerThanTheRestoredBackupAreReportedAndNeverRemoved() async throws {
        let fixture = try await PR46Fixture.make(), copyID = CopyID()
        let seeded = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: .init(id: SourceID(), verifiedSerial: "SYNTHETIC-SEED", originalName: "synthetic-seed", recordedTime: "20250101000000", byteCount: UInt64(fixture.bytes.count)),
            copy: .init(id: copyID, relativePath: try ManagedRelativePath("audio/" + copyID.rawValue.uuidString.lowercased() + ".ogg"),
                        byteCount: UInt64(fixture.bytes.count), sha256: SHA256.hash(data: fixture.bytes).map { String(format: "%02x", $0) }.joined(), evidence: .p1StrictOgg), title: "synthetic-seed-title")
        try fixture.bytes.write(to: fixture.reference.location.appendingPathComponent(seeded.copy.relativePath.value), options: .withoutOverwriting)
        _ = try await fixture.library.registerCompleteCopy(seeded)
        let residue = try await repairResidue(fixture), left = RepairFiles(partials: 1, formals: 2, inodes: 2)
        #expect(try repairFiles(fixture.audio) == left)
        #expect(try await repairRows(fixture.library) == [2, 2, 2])
        await fixture.library.close()

        try await damage(fixture, table: "logical_recordings")
        let state = await LibraryRecovery.inspect(fixture.reference)
        #expect(state.condition == .damaged && state.verifiedBackups.map(\.recordingCount) == [1])
        _ = try await LibraryRecovery.restore(fixture.reference, backup: try #require(state.verifiedBackups.first).number)
        #expect(try repairFiles(fixture.audio) == left)

        for _ in 1...2 {
            let library = try await KoeLibrary.open(.openExisting(fixture.reference)), repair = LocalRepair(library: library)
            let report = try await repair.recheck()
            #expect(report.items.isEmpty && report.unattributedTemporaries == 1 && report.unattributedFiles == 1)
            #expect(await issue { _ = try await repair.cleanRedundantTemporary(residue.operation) } == .notFound)
            #expect(try await repairRows(library) == [1, 1, 1]) // the newer file is not guessed into the library
            #expect(try await library.recording(seeded.recordingID)?.registration == seeded)
            await library.close()
            #expect(try repairFiles(fixture.audio) == left)
            for url in [residue.part, residue.formal] { #expect(try Data(contentsOf: url) == fixture.bytes) }
        }
        await fixture.cleanup()
    }

    // The backup holds the receipt but not yet the registration, so the same file
    // is registered in the damaged database and again after the restore.
    @Test(arguments: [false, true])
    func restoredReceiptRegistersThePublishedFileExactlyOnce(cleanedBeforeDamage: Bool) async throws {
        let fixture = try await PR46Fixture.make()
        let queue = DownloadQueue(source: fixture.source(), directory: try DownloadDirectory(root: fixture.audio), managedPolicy: PR46NoCommit(base: fixture.policy()))
        let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
        try await queue.start(); let download = try await pr46Report(events); await queue.shutdown()
        guard case .saved(let copy) = download.download, let operation = download.registration.map({ OperationID($0.operationID) }) else { throw CompositionSetup() }
        #expect(try await repairRows(fixture.library) == [0, 0, 0])
        let statePath = fixture.reference.location.appendingPathComponent("state").path, libraryID = fixture.reference.libraryID
        let backup = try await fixture.library.withValidatedDatabase { database in try database.validatedRead { db in
            guard let vault = try LibraryBackupVault.open(statePath: statePath, libraryID: libraryID, create: true) else { throw CompositionSetup() }
            return try vault.capture(db)
        } }

        let first = LocalRepair(library: fixture.library)
        _ = try await first.recheck()
        let registered = try #require(try await fixture.library.registration(for: operation))
        if cleanedBeforeDamage { #expect(try await first.cleanRedundantTemporary(operation).outcome == .removed) }
        let left = RepairFiles(partials: cleanedBeforeDamage ? 0 : 1, formals: 1, inodes: 1)
        #expect(try repairFiles(fixture.audio) == left)
        await fixture.library.close()

        try await damage(fixture, table: "logical_recordings")
        _ = try await LibraryRecovery.restore(fixture.reference, backup: backup.number)
        for opening in 1...2 {
            let library = try await KoeLibrary.open(.openExisting(fixture.reference)), repair = LocalRepair(library: library)
            #expect(try await repairRows(library) == (opening == 1 ? [0, 0, 0] : [1, 1, 1]))
            let before = try await repair.inspect()
            #expect(before.items.map(\.action) == (opening == 1 ? [.recheckLocally] : []))
            #expect(try await repair.recheck().registrationStillRefused == false)
            #expect(try await repairRows(library) == [1, 1, 1])
            #expect(try await library.registration(for: operation) == registered) // same recording, copy and operation
            let pending = opening == 1 && !cleanedBeforeDamage
            #expect(try await repair.cleanRedundantTemporary(operation).outcome == (pending ? .removed : .alreadyClean))
            #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
            #expect(try Data(contentsOf: copy.location) == fixture.bytes)
            await library.close()
        }
        await fixture.cleanup()
    }
}
#endif
