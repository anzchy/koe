import Foundation
import CryptoKit
import GRDB

// Public domain adapter; all work stays on the library's existing actor/queue.
// The first RED intentionally refuses data operations after genuine validation.
public struct RetentionObservationStore: Sendable {
    private let library: KoeLibrary
    public init(library: KoeLibrary) { self.library = library }
    public func prepare() async throws {
        try await library.withValidatedDatabase { db in try db.ensureBusinessMigrations() }
    }
    public func recordDownload(_ record: RetentionDownloadRecord) async throws {
        try await library.withValidatedDatabase { database in
            try database.ensureBusinessMigrations()
            try database.validatedWrite { _ -> Void in throw StoreIssue.implementationPending }
        }
    }
    public func appendObservation(_ observation: RetentionObservation, for attemptID: AttemptID) async throws {
        try await library.withValidatedDatabase { database in
            try database.validatedWrite { _ -> Void in throw StoreIssue.implementationPending }
        }
    }
    public func history(for attemptID: AttemptID) async throws -> RetentionHistory? {
        try await library.withValidatedDatabase { database in
            try database.validatedRead { _ -> RetentionHistory? in throw StoreIssue.implementationPending }
        }
    }
}

// The sole central catalog owner adds this after C2. Real DDL and its matching
// metadata are applied together by the existing transactional migration runner.
extension LibraryBusinessMigration {
    static var retentionObservations: Self {
        let facts = """
            CREATE TABLE retention_download_facts (
                attempt_id TEXT PRIMARY KEY NOT NULL,
                physical_result TEXT NOT NULL CHECK(physical_result IN ('completeCopySaved','noCompleteCopy')),
                recording_id TEXT REFERENCES logical_recordings(recording_id),
                copy_id TEXT REFERENCES local_copies(copy_id),
                CHECK((recording_id IS NULL) = (copy_id IS NULL)),
                CHECK(physical_result='completeCopySaved' OR (recording_id IS NULL AND copy_id IS NULL)));
            """
        let observations = """
            CREATE TABLE retention_observations (
                sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                observation_id TEXT NOT NULL UNIQUE,
                attempt_id TEXT NOT NULL REFERENCES retention_download_facts(attempt_id),
                stage TEXT NOT NULL CHECK(stage IN ('afterDownload','afterReconnect','readOnlyRecheck')),
                evidence TEXT NOT NULL CHECK(evidence IN ('completeComparablePresent','completeComparableAbsent','unconfirmed')));
            """
        let index = "CREATE INDEX retention_observations_attempt ON retention_observations(attempt_id, sequence);"
        let sql = [facts, observations, index].joined(separator: "\n")
        let checksum = SHA256.hash(data: Data(sql.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self(registration: .init(identifier: "c5.retention-observations.v1", owner: "C5", sequence: 3),
                    checksum: checksum, apply: { db in try db.execute(sql: sql) }, validate: { db in
            let definitions = [("retention_download_facts", facts, ["attempt_id", "physical_result", "recording_id", "copy_id"]),
                               ("retention_observations", observations, ["sequence", "observation_id", "attempt_id", "stage", "evidence"])]
            for (name, definition, expectedColumns) in definitions {
                let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(name))")
                guard columns.map({ (row: Row) -> String in row["name"] }) == expectedColumns,
                      let stored = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name=?", arguments: [name]),
                      retentionSQLShape(stored) == retentionSQLShape(definition) else { throw StoreIssue.storageUnavailable }
            }
            guard let storedIndex = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='index' AND name='retention_observations_attempt'"),
                  retentionSQLShape(storedIndex) == retentionSQLShape(index) else { throw StoreIssue.storageUnavailable }
        })
    }
}
private func retentionSQLShape(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
        .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}
