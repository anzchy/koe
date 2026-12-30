#if os(macOS)
import Foundation
import CryptoKit
import GRDB
import KoeDownload
@testable import KoeStore

// Isolated synthetic libraries only. A C1-era library is what createNew writes
// today: its v1 DDL has been byte-identical since the first C1 commit.
let c7OldTables = "library_header,local_copies,logical_recordings,migration_registrations,recording_sources,registration_operations"
enum C7Setup: Error { case fixture, childNotReady, helperMissing }

func c7OldLibrary(_ fixture: C5RetentionFixture, withC2: Bool = false) async throws {
    let library = try await KoeLibrary.open(.createNew(fixture.root))
    try await fixture.seed(library)
    if withC2 { try await library.withValidatedDatabase { try $0.applyBusinessMigrations([.downloadRegistration]) } }
    await library.close()
    guard try await fixture.sql("SELECT count(*) FROM sqlite_master WHERE name='retention_download_facts'") == "0" else { throw C7Setup.fixture }
}
extension C5RetentionFixture {
    var layout: LibraryLayout { LibraryLayout(root: root) }
    var state: URL { root.location.appendingPathComponent("state") }
    var backups: URL { state.appendingPathComponent("backups") }
    var audioFile: URL { root.location.appendingPathComponent(registration.copy.relativePath.value) }
    func backup(_ number: Int) -> URL { backups.appendingPathComponent(LibraryBackupVault.name(number, ".sqlite")) }
    // Every stored fact of the one recording, written out from the fixture's
    // own input rather than from anything the library returned.
    var expectedFacts: String {
        func key<D: StoreIDDomain>(_ id: StoreID<D>) -> String { id.rawValue.uuidString.lowercased() }
        let r = registration
        return [key(r.operationID), key(r.attemptID), key(r.recordingID), "synthetic-c5-title", key(r.source.id), "SYNTHETIC-C5-ALPHA",
                "synthetic-c5-entry", "20260101000000", String(bytes.count), key(r.copy.id), r.copy.relativePath.value, r.copy.sha256].joined(separator: "|")
    }
    // /usr/bin/sqlite3 is a separate process and a separate SQLite build.
    func facts(at database: URL? = nil) async throws -> String {
        try await c7SQLite(database ?? layout.databaseLocation, """
            SELECT o.operation_id,o.attempt_id,r.recording_id,r.title,s.source_id,s.verified_serial,s.original_name,s.recorded_time,
                c.byte_count,c.copy_id,c.relative_path,c.sha256
            FROM registration_operations o JOIN logical_recordings r USING(recording_id) JOIN recording_sources s USING(source_id) JOIN local_copies c USING(copy_id)
            """)
    }
    func names(_ directory: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted() }
    func page(of object: String) async throws -> (offset: UInt64, size: Int) {
        guard let root = UInt64(try await sql("SELECT rootpage FROM sqlite_master WHERE name='\(object)'")),
              let size = Int(try await sql("PRAGMA page_size")), root > 1 else { throw C7Setup.fixture }
        return ((root - 1) * UInt64(size), size)
    }
    // Overwrites one whole b-tree page in place and moves SQLite's change
    // counter, so an already open connection cannot answer from its cache.
    func damagePage(of object: String) async throws {
        let page = try await page(of: object)
        try overwrite(page.offset, Data(repeating: 0xFF, count: page.size))
        try overwrite(24, Data([0x7F, 0, 0, 1]))
    }
    func overwrite(_ offset: UInt64, _ data: Data) throws {
        let file = try FileHandle(forWritingTo: layout.databaseLocation)
        defer { try? file.close() }
        try file.seek(toOffset: offset); try file.write(contentsOf: data); try file.synchronize()
    }
    func edit(_ statement: String) async throws { _ = try await c7SQLite(layout.databaseLocation, statement, readOnly: false) }
}
func c7SQLite(_ database: URL, _ query: String, readOnly: Bool = true) async throws -> String {
    try await StoreTestBlocking.run {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = (readOnly ? ["-readonly"] : []) + [database.path, query]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw C7Setup.fixture }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
func c7Tables(_ database: URL) async throws -> String {
    try await c7SQLite(database, "SELECT group_concat(name) FROM (SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name)")
}
func c7Issue(_ body: () async throws -> Void) async -> StoreIssue? {
    do { try await body(); return nil } catch { return error as? StoreIssue ?? .storageUnavailable }
}
func c7Upgrade(_ fixture: C5RetentionFixture, catalog: [LibraryBusinessMigration] = LibraryDatabase.businessMigrations,
               observe: (@Sendable (LibraryUpgradeStep) throws -> Void)? = nil) async throws {
    let library = try await KoeLibrary.open(.openExisting(fixture.root))
    do { try await library.withValidatedDatabase { try $0.upgradeBusinessMigrations(catalog, observe: observe) } }
    catch { await library.close(); throw error }
    await library.close()
}
// Fixture-only step used to fail or stall a real transaction. Not a reserved
// production identifier or sequence.
func c7Step(_ body: @escaping @Sendable (Database) throws -> Void) -> LibraryBusinessMigration {
    LibraryBusinessMigration(registration: .init(identifier: "synthetic.c7.fixture", owner: "Synthetic",
        sequence: UInt32(LibraryDatabase.businessMigrations.count + 2)), checksum: String(repeating: "a", count: 64), apply: body, validate: { _ in })
}
#endif
