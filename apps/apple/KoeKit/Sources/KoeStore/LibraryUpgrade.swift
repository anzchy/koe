import Foundation
import GRDB

// Internal observation of real durable boundaries. A throwing observer is the
// synthetic failure at that boundary; production passes none.
enum LibraryUpgradeStep: Equatable, Sendable {
    case backupCopied, backupVerified, migrationAppliedInTransaction, migrationCommitted
}

extension LibraryDatabase {
    // The one entry for schema changes on an existing library: verified backup
    // first, then the existing transactional runner. If the backup cannot be
    // produced and read back, no migration statement runs.
    func upgradeBusinessMigrations(_ catalog: [LibraryBusinessMigration],
                                   observe: (@Sendable (LibraryUpgradeStep) throws -> Void)? = nil) throws {
        let assets: LibraryAssetSnapshot? = try validatedRead { db in
            guard try Self.hasPendingMigration(catalog, db: db), try Self.holdsUserData(db) else { return nil }
            try LibraryIntegrity.requireIntact(db)
            let vault = try LibraryBackupVault.open(statePath: Self.statePath(db), libraryID: rootReferenceID, create: true)
            guard let vault else { throw StoreIssue.storageUnavailable }
            _ = try vault.capture(db) { step in
                try observe?(step == .copied ? .backupCopied : .backupVerified)
            }
            return try LibraryAssetSnapshot(db)
        }
        guard let assets else { try applyBusinessMigrations(catalog); return }
        // Same metadata and DDL, plus a check inside the runner's transaction:
        // a step that changes recorded facts or damages the file rolls back.
        let guarded = catalog.map { entry in
            LibraryBusinessMigration(registration: entry.registration, checksum: entry.checksum, apply: { db in
                try entry.apply(db)
                try assets.requireUnchanged(db)
                try LibraryIntegrity.requireIntact(db)
                try observe?(.migrationAppliedInTransaction)
            }, validate: entry.validate)
        }
        try applyBusinessMigrations(guarded)
        try observe?(.migrationCommitted)
    }
    private static func hasPendingMigration(_ catalog: [LibraryBusinessMigration], db: Database) throws -> Bool {
        guard try tableExists("business_migrations", db: db) else { return !catalog.isEmpty }
        let applied = Set(try String.fetchAll(db, sql: "SELECT identifier FROM business_migrations"))
        return catalog.contains { !applied.contains($0.registration.identifier) }
    }
    // A library that only holds its own header has nothing a backup would save.
    private static func holdsUserData(_ db: Database) throws -> Bool {
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'
                AND name NOT IN ('library_header','migration_registrations','business_migrations')
            """)
        for table in tables where try Row.fetchOne(db, sql: "SELECT 1 FROM \(table.quotedDatabaseIdentifier) LIMIT 1") != nil { return true }
        return false
    }
    private static func tableExists(_ name: String, db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?", arguments: [name]) == 1
    }
    // The path SQLite actually has open, already validated by the root lease in
    // this same turn. Its parent is the managed state directory.
    private static func statePath(_ db: Database) throws -> String {
        guard let row = try Row.fetchOne(db, sql: "PRAGMA database_list"), let file: String = row["file"],
              file.hasSuffix("/state/library.sqlite") else { throw StoreIssue.storageUnavailable }
        return String(file.dropLast("/library.sqlite".count))
    }
}

// Recordings, sources, copies and registrations as they were before upgrading.
// A later migration may add columns or tables, never alter these stored values.
struct LibraryAssetSnapshot: Sendable {
    private struct Table: Sendable { let name: String; let columns: [String]; let digest: String }
    private let tables: [Table]
    init(_ db: Database) throws {
        tables = try ["logical_recordings", "recording_sources", "local_copies", "registration_operations"].map { name in
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(name))").map { (row: Row) -> String in row["name"] }
            guard !columns.isEmpty else { throw StoreIssue.storageUnavailable }
            return Table(name: name, columns: columns, digest: try Self.digest(name, columns, db))
        }
    }
    func requireUnchanged(_ db: Database) throws {
        for table in tables {
            let current = Set(try Row.fetchAll(db, sql: "PRAGMA table_info(\(table.name))").map { (row: Row) -> String in row["name"] })
            guard current.isSuperset(of: table.columns),
                  try Self.digest(table.name, table.columns, db) == table.digest else { throw StoreIssue.storageUnavailable }
        }
    }
    private static func digest(_ table: String, _ columns: [String], _ db: Database) throws -> String {
        var hash = LibraryValueHash()
        let list = columns.map(\.quotedDatabaseIdentifier).joined(separator: ",")
        let rows = try Row.fetchCursor(db, sql: "SELECT \(list) FROM \(table) ORDER BY \(columns[0].quotedDatabaseIdentifier)")
        while let row = try rows.next() { hash.add(row) }
        return hash.finish()
    }
}
