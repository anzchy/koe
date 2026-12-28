import Foundation
import CryptoKit
import GRDB

// Public domain adapter; all work stays on the library's existing actor/queue.
public struct RetentionObservationStore: Sendable {
    private let library: KoeLibrary
    public init(library: KoeLibrary) { self.library = library }
    public func prepare() async throws {
        try await library.withValidatedDatabase { db in try db.ensureBusinessMigrations() }
    }
    public func recordDownload(_ record: RetentionDownloadRecord) async throws {
        try await library.withValidatedDatabase { database in
            try retentionValidateRecord(record)
            try database.ensureBusinessMigrations()
            try database.validatedWrite { db in
                guard try retentionSchemaReady(db) else { throw StoreIssue.storageUnavailable }
                if let existing = try retentionRecord(record.attemptID, db: db) {
                    guard existing == record else { throw StoreIssue.operationConflict }
                    return
                }
                if let recording = record.recordingID, let copy = record.copyID {
                    let recordingKey = LibraryDatabase.key(recording), copyKey = LibraryDatabase.key(copy)
                    let owner = try String.fetchOne(db, sql: "SELECT recording_id FROM local_copies WHERE copy_id=?", arguments: [copyKey])
                    guard owner == recordingKey,
                          try Int.fetchOne(db, sql: "SELECT count(*) FROM logical_recordings WHERE recording_id=?", arguments: [recordingKey]) == 1 else {
                        throw StoreIssue.invalidRequest
                    }
                }
                // Physical saved may precede registration. Nil links are facts
                // without attribution, never a reason to invent or downgrade it.
                try db.execute(sql: "INSERT INTO retention_download_facts(attempt_id,physical_result,recording_id,copy_id) VALUES(?,?,?,?)",
                    arguments: [LibraryDatabase.key(record.attemptID), record.download.rawValue,
                                record.recordingID.map { LibraryDatabase.key($0) }, record.copyID.map { LibraryDatabase.key($0) }])
            }
        }
    }
    public func appendObservation(_ observation: RetentionObservation, for attemptID: AttemptID) async throws {
        try await library.withValidatedDatabase { database in
            try database.validatedWrite { db in
                // Rechecks do not prepare a schema or manufacture a download.
                guard try retentionSchemaReady(db), try retentionRecord(attemptID, db: db) != nil else { throw StoreIssue.notFound }
                let key = LibraryDatabase.key(observation.id), attempt = LibraryDatabase.key(attemptID)
                if let existing = try Row.fetchOne(db, sql: "SELECT attempt_id,observation_id,stage,evidence FROM retention_observations WHERE observation_id=?", arguments: [key]) {
                    let existingAttempt: String = existing["attempt_id"]
                    guard existingAttempt == attempt, try retentionObservation(existing) == observation else { throw StoreIssue.operationConflict }
                    return
                }
                try db.execute(sql: "INSERT INTO retention_observations(observation_id,attempt_id,stage,evidence) VALUES(?,?,?,?)",
                    arguments: [key, attempt, observation.stage.rawValue, observation.evidence.rawValue])
            }
        }
    }
    public func history(for attemptID: AttemptID) async throws -> RetentionHistory? {
        try await library.withValidatedDatabase { database in
            try database.validatedRead { db in
                guard try retentionSchemaReady(db), let record = try retentionRecord(attemptID, db: db) else { return nil }
                let rows = try Row.fetchAll(db, sql: "SELECT observation_id,stage,evidence FROM retention_observations WHERE attempt_id=? ORDER BY sequence",
                                            arguments: [LibraryDatabase.key(attemptID)])
                return RetentionHistory(record: record, observations: try rows.map { try retentionObservation($0) })
            }
        }
    }
}

private func retentionValidateRecord(_ record: RetentionDownloadRecord) throws {
    guard (record.recordingID == nil) == (record.copyID == nil),
          record.download == .completeCopySaved || (record.recordingID == nil && record.copyID == nil) else { throw StoreIssue.invalidRequest }
}

// A C1/C2-only library may not have this business schema yet. Reads remain
// genuinely read-only; untracked/partial tables are not trusted as applied DDL.
private func retentionSchemaReady(_ db: Database) throws -> Bool {
    let tables = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('retention_download_facts','retention_observations')") ?? 0
    let hasRegistry = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='business_migrations'") == 1
    if hasRegistry,
       try Int.fetchOne(db, sql: "SELECT count(*) FROM business_migrations WHERE identifier='c5.retention-observations.v1'") == 1 {
        guard tables == 2 else { throw StoreIssue.storageUnavailable }
        return true
    }
    guard tables == 0 else { throw StoreIssue.storageUnavailable }
    return false
}

private func retentionRecord(_ attemptID: AttemptID, db: Database) throws -> RetentionDownloadRecord? {
    guard let row = try Row.fetchOne(db, sql: "SELECT physical_result,recording_id,copy_id FROM retention_download_facts WHERE attempt_id=?",
                                     arguments: [LibraryDatabase.key(attemptID)]) else { return nil }
    let rawFact: String = row["physical_result"], rawRecording: String? = row["recording_id"], rawCopy: String? = row["copy_id"]
    guard let fact = RetentionDownloadFact(rawValue: rawFact) else { throw StoreIssue.storageUnavailable }
    let recording: RecordingID?, copy: CopyID?
    if let rawRecording, let rawCopy {
        guard let recordingUUID = UUID(uuidString: rawRecording), let copyUUID = UUID(uuidString: rawCopy),
              fact == .completeCopySaved else { throw StoreIssue.storageUnavailable }
        recording = RecordingID(recordingUUID); copy = CopyID(copyUUID)
    } else {
        guard rawRecording == nil && rawCopy == nil else { throw StoreIssue.storageUnavailable }
        recording = nil; copy = nil
    }
    return RetentionDownloadRecord(attemptID: attemptID, download: fact, recordingID: recording, copyID: copy)
}

private func retentionObservation(_ row: Row) throws -> RetentionObservation {
    let rawID: String = row["observation_id"], rawStage: String = row["stage"], rawEvidence: String = row["evidence"]
    guard let id = UUID(uuidString: rawID), let stage = RetentionObservationStage(rawValue: rawStage),
          let evidence = RetentionObservationEvidence(rawValue: rawEvidence) else { throw StoreIssue.storageUnavailable }
    return RetentionObservation(id: RetentionObservationID(id), stage: stage, evidence: evidence)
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
