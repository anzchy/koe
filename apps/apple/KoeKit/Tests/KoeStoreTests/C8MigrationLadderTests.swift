#if os(macOS)
import Foundation
import CryptoKit
import GRDB
import Testing
import KoeDownload
import KoeSession
@testable import KoeStore

// Each old version is rebuilt by running exactly the steps that version had.
// These fingerprints come from the commits that introduced each version, not
// from today's code: tools/ticket43_schema_fingerprints.py recomputes them.
// An upgraded library stores `checksum`, and is refused if it no longer matches.
private let c8Versions: [(identifier: String, schema: String, checksum: String)] = [
    ("c1.initial.v1", "eab9f2799b0ac13aec7a902c3a73d2c75eec0a57cf420d78fe22c65930ac97a5",
     "11a13c5b0cc1f8c200d7f6692d6206437a9c91f130f85ffcfb1cbe4960b0ca96"),
    ("c2.download-registration.v1", "7a9951ce2e31fba61faf1e0d258a6d4881b323e218ccec92243501fac5ba2bb7",
     "2b13500028495b26a340cc91d951cf45de5e603d74f0e80f19b751d9ab69c360"),
    ("c5.retention-observations.v1", "4994a324c06c78d368ad853b540389f494286b1e5ba3c70329d3731607ec2156",
     "ea39cbf8ca46232d0a463a8438c7f5a491b7628ae2b3a9f39734216161b5e87f"),
    ("c4.task-journal.v1", "350475c084789f5b11e8050be49259c8c626832b2e160f8619d11c1b4b62b5c7",
     "659ef3ee3930211c6de9acc5c6f1a7e425f3d8870159f56ea298ca42aadbc509")
]

private func c8Schema(_ root: ManagedLibraryRoot) throws -> String {
    let text: String = try c4Database(root) { db in
        let rows = try Row.fetchAll(db, sql: """
            SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL
                AND name NOT LIKE 'sqlite_%' AND name != 'business_migrations' ORDER BY name
            """)
        var result = ""
        for row in rows {
            let name: String = row["name"], sql: String = row["sql"]
            result += name + "=" + sql.filter { !$0.isWhitespace } + "\n"
        }
        return result
    }
    return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}
private func c8Backups(_ fixture: C5RetentionFixture, condition: LibraryCondition = .ready) async -> [LibraryBackupReference] {
    let report = await LibraryRecovery.inspect(fixture.root)
    #expect(report.condition == condition)
    return report.verifiedBackups.sorted { $0.number < $1.number }
}

@Suite(.storeExecutor) struct C8MigrationLadderTests {
    // The one recording, its title and its audio, read by a separate SQLite process.
    private func requireSameData(_ fixture: C5RetentionFixture, version: Int) async throws {
        #expect(try c8Schema(fixture.root) == c8Versions[version - 1].schema)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
        #expect(try c4Count(fixture.root, "PRAGMA user_version") == 1)
        guard version > 1 else { return }
        let applied = try await fixture.sql("SELECT group_concat(identifier) FROM (SELECT identifier FROM business_migrations ORDER BY sequence)")
        #expect(applied == c8Versions.prefix(version).map { $0.identifier }.joined(separator: ","))
        let stored = try await fixture.sql("SELECT group_concat(checksum) FROM (SELECT checksum FROM business_migrations ORDER BY sequence)")
        #expect(stored == c8Versions.prefix(version).map { $0.checksum }.joined(separator: ","))
    }

    @Test func everyVersionUpgradesInOrderAndKeepsTheDataWrittenByEarlierVersions() async throws {
        let fixture = try C5RetentionFixture()
        defer { withExtendedLifetime(fixture) {} }
        // Version 1: one registered recording with a title and a real file.
        try await c7OldLibrary(fixture)
        try await requireSameData(fixture, version: 1)
        #expect(await c8Backups(fixture, condition: .upgradeAvailable).isEmpty)

        // Version 2, then an unfinished download written with version 2's tables only.
        try await c7Upgrade(fixture, catalog: [.downloadRegistration])
        let source = RecordingSource(id: SourceID(), verifiedSerial: fixture.registration.source.verifiedSerial,
            originalName: "synthetic-c8-interrupted", recordedTime: "20260102000000", byteCount: 4_096)
        let intent = DownloadRegistrationIntent(libraryID: fixture.root.libraryID, operationID: OperationID(), attemptID: AttemptID(),
            batchID: BatchID(), itemID: ItemID(), recordingID: RecordingID(), source: source,
            selection: .init(sessionGeneration: UUID(), selectionID: UUID(), independentCount: 1, observedCount: 1, matchingTargets: 1), mode: .ordinary)
        let second = try await KoeLibrary.open(.openExisting(fixture.root))
        try await second.withValidatedDatabase { try $0.persistDownloadIntent(intent) }
        await second.close()
        try await requireSameData(fixture, version: 2)

        // Version 3 through its public entry, then both card observations.
        let rows = [RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent),
                    RetentionObservation(stage: .afterReconnect, evidence: .completeComparableAbsent)]
        let third = try await KoeLibrary.open(.openExisting(fixture.root)), retention = RetentionObservationStore(library: third)
        try await retention.prepare()
        try await retention.recordDownload(fixture.linkedRecord())
        for row in rows { try await retention.appendObservation(row, for: fixture.registration.attemptID) }
        await third.close()
        try await requireSameData(fixture, version: 3)

        // Version 4, the current one, through its public entry, then a task.
        let card = try await C8Card.make(inventory: SuppliedCandidateInventory())
        let seed = try TaskJournalItemSeed(selection: try await card.select(0)), batch = BatchID()
        let fourth = try await KoeLibrary.open(.openExisting(fixture.root)), journal = TaskJournalStore(library: fourth)
        try await journal.prepare()
        try await journal.createBatch(batch, items: [seed])
        await fourth.close()
        try await requireSameData(fixture, version: 4)

        // One verified backup per step, each with the earlier version and the same recording.
        let backups = await c8Backups(fixture)
        #expect(backups == [LibraryBackupReference(number: 1, appliedSequence: 1, recordingCount: 1),
                            LibraryBackupReference(number: 2, appliedSequence: 2, recordingCount: 1),
                            LibraryBackupReference(number: 3, appliedSequence: 3, recordingCount: 1)])
        for number in 1...3 {
            #expect(try await c7SQLite(fixture.backup(number), "PRAGMA integrity_check") == "ok")
            #expect(try await fixture.facts(at: fixture.backup(number)) == fixture.expectedFacts)
        }

        // The current version still reads what every earlier version wrote.
        let current = try await KoeLibrary.open(.openExisting(fixture.root))
        let listed = try await current.recordings()
        #expect(listed.map(\.id) == [fixture.registration.recordingID])
        #expect(listed.first?.title == fixture.registration.title && listed.first?.fileState == .present)
        #expect(try await current.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        let handoff = try await DownloadRegistrationHandoff(library: current).resolution(for: intent.operationID)
        #expect(handoff?.state == .intended)
        #expect(try await TaskJournalStore(library: current).batches().map(\.id) == [batch])
        await current.close()
        let reader = try await fixture.run("queryExisting", attemptID: fixture.registration.attemptID)
        #expect(reader.code == 0 && reader.reply?.history?.record == fixture.linkedRecord())
        #expect(reader.reply?.history?.observations == rows)
        let found = try await C8CLI.run("lookup", root: fixture.root, sandbox: fixture.sandbox, recording: fixture.registration.recordingID)
        #expect(found.status == 0 && found.stdout == Data("LIBRARY record=found\n".utf8))
    }

    // Users may skip releases: opening any old version in the current one ends
    // with the same tables and the same data as upgrading step by step.
    @Test(arguments: [1, 2, 3])
    func anyOldVersionReachesTheCurrentOneDirectly(version: Int) async throws {
        let fixture = try C5RetentionFixture()
        defer { withExtendedLifetime(fixture) {} }
        try await c7OldLibrary(fixture, withC2: version == 2)
        if version == 3 { try await c7Upgrade(fixture) }
        try await requireSameData(fixture, version: version)
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        try await TaskJournalStore(library: library).prepare()
        await library.close()
        try await requireSameData(fixture, version: 4)
        #expect(await c8Backups(fixture).last?.appliedSequence == UInt32(version))
    }
}
#endif
