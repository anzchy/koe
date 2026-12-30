#if os(macOS)
import Foundation
import Darwin
import Testing
@testable import KoeStore

// Bytes of everything a refused inspection, open or restore must leave alone.
struct C7Untouched: Equatable {
    let database: Data
    let identity: Data
    let audio: Data
    let stateNames: [String]
    let backups: [String: Data]
    init(_ fixture: C5RetentionFixture) throws {
        database = try Data(contentsOf: fixture.layout.databaseLocation)
        identity = try Data(contentsOf: fixture.layout.identityLocation)
        audio = try Data(contentsOf: fixture.audioFile)
        stateNames = fixture.names(fixture.state)
        var files: [String: Data] = [:]
        for name in fixture.names(fixture.backups) {
            files[name] = try Data(contentsOf: fixture.backups.appendingPathComponent(name))
        }
        backups = files
    }
}
func c7UpgradedLibrary() async throws -> C5RetentionFixture {
    let fixture = try C5RetentionFixture()
    try await c7OldLibrary(fixture)
    try await c7Upgrade(fixture)
    return fixture
}
// Changes rows through the system sqlite3, then proves with a second process
// that the file is still physically sound: only its registration is wrong.
func c7EditIntact(_ fixture: C5RetentionFixture, _ statement: String) async throws {
    let before = try Data(contentsOf: fixture.layout.databaseLocation)
    try await fixture.edit(statement)
    guard try Data(contentsOf: fixture.layout.databaseLocation) != before,
          try await fixture.sql("PRAGMA integrity_check") == "ok",
          try await fixture.sql("SELECT count(*) FROM pragma_foreign_key_check") == "0",
          try await fixture.facts() == fixture.expectedFacts else { throw C7Setup.fixture }
}
// The upgrade path refuses to back up such a library, so the production vault
// is called directly under the real writer lease. It copies, verifies and
// writes its own manifest; the test never edits a backup or a manifest.
func c7CaptureCurrentState(_ fixture: C5RetentionFixture) throws -> LibraryBackupReference {
    let (lease, _) = try LibraryRootLease.acquire(.openExisting(fixture.root))
    defer { lease.release() }
    let statePath = String(lease.databasePath.dropLast("/library.sqlite".count))
    guard let vault = try LibraryBackupVault.open(statePath: statePath, libraryID: fixture.root.libraryID, create: true) else { throw C7Setup.fixture }
    return try LibraryIntegrity.readOnly(lease.databasePath) { try vault.capture($0) }
}
func c7OpenIssue(_ fixture: C5RetentionFixture) async -> StoreIssue? {
    await c7Issue {
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        await library.close()
    }
}
#endif
