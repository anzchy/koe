import Foundation
import GRDB

// Only actor-private value-producing reads/writes escape this wrapper. GRDB's
// serialized queue and its rows/connections never enter the public contract.
final class LibraryDatabase: @unchecked Sendable {
    private let queue: DatabaseQueue
    private let root: LibraryRootLease
    init(root: LibraryRootLease, create: Bool) throws {
        self.root = root
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.prepareDatabase { _ in try root.validate(requireIdentity: !create) }
        queue = try DatabaseQueue(path: root.databasePath, configuration: configuration)
        do {
            if !create { try queue.read { try Self.checkHeader($0, libraryID: root.reference.libraryID) } }
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA journal_mode = DELETE")
                try db.execute(sql: "PRAGMA synchronous = FULL")
            }
            if create { try queue.write { try Self.createV1($0, libraryID: root.reference.libraryID) } }
        } catch { try? queue.close(); throw error }
    }
    func close() { try? queue.close() }
    func validate() throws {
        try queue.read { db in try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID) }
    }
    private static func key<D: StoreIDDomain>(_ id: StoreID<D>) -> String { id.rawValue.uuidString.lowercased() }
    private static func uuid(_ value: String) throws -> UUID {
        guard let id = UUID(uuidString: value) else { throw StoreIssue.storageUnavailable }; return id
    }
    private static func createV1(_ db: Database, libraryID: LibraryID) throws {
        let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'") ?? 0
        guard count == 0 else { throw StoreIssue.rootIdentityMismatch }
        try db.execute(sql: """
            CREATE TABLE library_header (singleton INTEGER PRIMARY KEY CHECK(singleton=1), library_id TEXT NOT NULL, schema_version INTEGER NOT NULL);
            CREATE TABLE logical_recordings (recording_id TEXT PRIMARY KEY NOT NULL, title TEXT);
            CREATE TABLE recording_sources (source_id TEXT PRIMARY KEY NOT NULL, recording_id TEXT NOT NULL REFERENCES logical_recordings(recording_id),
                verified_serial TEXT NOT NULL, original_name TEXT NOT NULL, recorded_time TEXT NOT NULL, byte_count INTEGER NOT NULL CHECK(byte_count>0));
            CREATE TABLE local_copies (copy_id TEXT PRIMARY KEY NOT NULL, recording_id TEXT NOT NULL REFERENCES logical_recordings(recording_id),
                source_id TEXT NOT NULL REFERENCES recording_sources(source_id), relative_path TEXT NOT NULL UNIQUE,
                byte_count INTEGER NOT NULL CHECK(byte_count>0), sha256 TEXT NOT NULL, evidence TEXT NOT NULL CHECK(evidence='p1StrictOgg'));
            CREATE TABLE registration_operations (operation_id TEXT PRIMARY KEY NOT NULL, attempt_id TEXT NOT NULL UNIQUE,
                recording_id TEXT NOT NULL REFERENCES logical_recordings(recording_id), source_id TEXT NOT NULL REFERENCES recording_sources(source_id),
                copy_id TEXT NOT NULL REFERENCES local_copies(copy_id), request_json BLOB NOT NULL);
            CREATE TABLE migration_registrations (identifier TEXT PRIMARY KEY NOT NULL, owner TEXT NOT NULL, sequence INTEGER NOT NULL UNIQUE);
            CREATE INDEX source_candidate_metadata ON recording_sources(verified_serial, original_name, recorded_time, byte_count);
            CREATE INDEX operation_recording ON registration_operations(recording_id);
            PRAGMA user_version = 1;
            """)
        try db.execute(sql: "INSERT INTO library_header VALUES(1, ?, 1)", arguments: [key(libraryID)])
        try db.execute(sql: "INSERT INTO migration_registrations VALUES('c1.initial.v1', 'C1', 1)")
    }
    private static func checkHeader(_ db: Database, libraryID: LibraryID) throws {
        guard try Int.fetchOne(db, sql: "PRAGMA user_version") == 1 else { throw StoreIssue.unsupportedVersion }
        let tables = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN
                ('library_header','logical_recordings','recording_sources','local_copies','registration_operations','migration_registrations')
            """)
        guard tables == 6 else { throw StoreIssue.storageUnavailable }
        guard let row = try Row.fetchOne(db, sql: "SELECT library_id, schema_version FROM library_header WHERE singleton=1") else { throw StoreIssue.storageUnavailable }
        let stored: String = row["library_id"], version: Int = row["schema_version"]
        guard stored == key(libraryID) else { throw StoreIssue.rootIdentityMismatch }
        guard version == 1 else { throw StoreIssue.unsupportedVersion }
        guard let initial = try Row.fetchOne(db, sql: "SELECT owner, sequence FROM migration_registrations WHERE identifier='c1.initial.v1'") else { throw StoreIssue.storageUnavailable }
        let owner: String = initial["owner"], sequence: Int64 = initial["sequence"]
        guard owner == "C1", sequence == 1 else { throw StoreIssue.storageUnavailable }
    }
    private func load(_ db: Database, predicate: String, arguments: StatementArguments) throws -> RegisteredRecording? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT o.operation_id, o.attempt_id, o.recording_id, r.title,
                s.source_id, s.verified_serial, s.original_name, s.recorded_time, s.byte_count AS source_bytes,
                c.copy_id, c.relative_path, c.byte_count AS copy_bytes, c.sha256, c.evidence
            FROM registration_operations o
            JOIN logical_recordings r ON r.recording_id=o.recording_id
            JOIN recording_sources s ON s.source_id=o.source_id
            JOIN local_copies c ON c.copy_id=o.copy_id
            WHERE \(predicate) ORDER BY o.rowid DESC LIMIT 1
            """, arguments: arguments) else { return nil }
        let sourceBytes: Int64 = row["source_bytes"], copyBytes: Int64 = row["copy_bytes"], evidence: String = row["evidence"]
        guard sourceBytes > 0, sourceBytes <= 128 * 1024 * 1024, sourceBytes == copyBytes,
              evidence == CompleteFileEvidence.p1StrictOgg.rawValue else { throw StoreIssue.storageUnavailable }
        let source = RecordingSource(id: SourceID(try Self.uuid(row["source_id"])), verifiedSerial: row["verified_serial"],
            originalName: row["original_name"], recordedTime: row["recorded_time"], byteCount: UInt64(sourceBytes))
        let copy = LibraryCopy(id: CopyID(try Self.uuid(row["copy_id"])), relativePath: try ManagedRelativePath(row["relative_path"]),
            byteCount: UInt64(copyBytes), sha256: row["sha256"], evidence: .p1StrictOgg)
        let registration = CompleteCopyRegistration(operationID: OperationID(try Self.uuid(row["operation_id"])),
            attemptID: AttemptID(try Self.uuid(row["attempt_id"])), recordingID: RecordingID(try Self.uuid(row["recording_id"])),
            source: source, copy: copy, title: row["title"])
        return RegisteredRecording(libraryID: root.reference.libraryID, registration: registration)
    }
    func recording(_ id: RecordingID) throws -> RegisteredRecording? {
        try queue.read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            return try load(db, predicate: "o.recording_id=?", arguments: [Self.key(id)])
        }
    }
    func registration(_ id: OperationID) throws -> RegisteredRecording? {
        try queue.read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            return try load(db, predicate: "o.operation_id=?", arguments: [Self.key(id)])
        }
    }
    func register(_ request: CompleteCopyRegistration, inspected: LibraryInspectedFile,
                  observation: (@Sendable (LibraryRegistrationObservation) -> Void)? = nil) throws -> RegisteredRecording {
        try queue.write { db in
            try root.validate(); try inspected.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            let op = Self.key(request.operationID), attempt = Self.key(request.attemptID), recording = Self.key(request.recordingID)
            let source = Self.key(request.source.id), copy = Self.key(request.copy.id)
            if let data = try Data.fetchOne(db, sql: "SELECT request_json FROM registration_operations WHERE operation_id=?", arguments: [op]) {
                guard let prior = try? JSONDecoder().decode(CompleteCopyRegistration.self, from: data) else { throw StoreIssue.storageUnavailable }
                guard prior == request else { throw StoreIssue.operationConflict }
                guard let result = try load(db, predicate: "o.operation_id=?", arguments: [op]) else { throw StoreIssue.storageUnavailable }
                return result
            }
            guard try String.fetchOne(db, sql: "SELECT operation_id FROM registration_operations WHERE attempt_id=?", arguments: [attempt]) == nil else { throw StoreIssue.operationConflict }
            if let row = try Row.fetchOne(db, sql: "SELECT title FROM logical_recordings WHERE recording_id=?", arguments: [recording]) {
                let title: String? = row["title"]
                guard request.title == nil || title == request.title else { throw StoreIssue.operationConflict } // never overwrite an existing title
                guard let prior = try load(db, predicate: "o.recording_id=?", arguments: [recording]) else { throw StoreIssue.storageUnavailable }
                let old = prior.registration
                guard old.source.verifiedSerial == request.source.verifiedSerial, old.source.originalName == request.source.originalName,
                      old.source.recordedTime == request.source.recordedTime, old.source.byteCount == request.source.byteCount,
                      old.copy.sha256 == request.copy.sha256 else { throw StoreIssue.operationConflict }
            } else {
                try db.execute(sql: "INSERT INTO logical_recordings(recording_id, title) VALUES(?, ?)", arguments: [recording, request.title])
            }
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM recording_sources WHERE source_id=?", arguments: [source]) {
                let oldRecording: String = row["recording_id"], serial: String = row["verified_serial"], name: String = row["original_name"], time: String = row["recorded_time"], bytes: Int64 = row["byte_count"]
                guard oldRecording == recording, serial == request.source.verifiedSerial, name == request.source.originalName,
                      time == request.source.recordedTime, bytes == Int64(request.source.byteCount) else { throw StoreIssue.operationConflict }
            } else {
                try db.execute(sql: "INSERT INTO recording_sources VALUES(?, ?, ?, ?, ?, ?)",
                    arguments: [source, recording, request.source.verifiedSerial, request.source.originalName, request.source.recordedTime, Int64(request.source.byteCount)])
            }
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM local_copies WHERE copy_id=?", arguments: [copy]) {
                let oldRecording: String = row["recording_id"], oldSource: String = row["source_id"], path: String = row["relative_path"], bytes: Int64 = row["byte_count"], sha: String = row["sha256"]
                guard oldRecording == recording, oldSource == source, path == request.copy.relativePath.value,
                      bytes == Int64(request.copy.byteCount), sha == request.copy.sha256 else { throw StoreIssue.operationConflict }
            } else {
                guard try String.fetchOne(db, sql: "SELECT copy_id FROM local_copies WHERE relative_path=?", arguments: [request.copy.relativePath.value]) == nil else { throw StoreIssue.operationConflict }
                try db.execute(sql: "INSERT INTO local_copies VALUES(?, ?, ?, ?, ?, ?, ?)",
                    arguments: [copy, recording, source, request.copy.relativePath.value, Int64(request.copy.byteCount), request.copy.sha256, request.copy.evidence.rawValue])
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try db.execute(sql: "INSERT INTO registration_operations VALUES(?, ?, ?, ?, ?, ?)",
                arguments: [op, attempt, recording, source, copy, try encoder.encode(request)])
            observation?(.transactionBeforeFinalValidation)
            try inspected.validate()
            observation?(.transactionAfterFinalValidation)
            guard let result = try load(db, predicate: "o.operation_id=?", arguments: [op]) else { throw StoreIssue.storageUnavailable }
            return result
        }
    }
    func candidates(_ source: RecordingSource) throws -> [LibraryCandidate] {
        try queue.read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.recording_id, c.copy_id, max(o.rowid) AS last_operation
                FROM local_copies c JOIN recording_sources s ON s.source_id=c.source_id
                JOIN registration_operations o ON o.copy_id=c.copy_id
                WHERE s.verified_serial=? AND s.original_name=? AND s.recorded_time=? AND s.byte_count=?
                GROUP BY c.recording_id, c.copy_id ORDER BY c.copy_id
                """, arguments: [source.verifiedSerial, source.originalName, source.recordedTime, Int64(source.byteCount)])
            return try rows.map { row in
                let operation: Int64 = row["last_operation"]
                guard let value = try load(db, predicate: "o.rowid=?", arguments: [operation]) else { throw StoreIssue.storageUnavailable }
                // C1 returns durable attribution, not a C3 full-health recheck.
                // Historical files are never marked reusable solely from DB data.
                return LibraryCandidate(recordingID: value.registration.recordingID, source: value.registration.source,
                    copy: value.registration.copy, health: .pendingReview)
            }
        }
    }
    func registerMigrations(_ registrations: [LibraryMigrationRegistration]) throws {
        try queue.write { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            for registration in registrations {
                guard !registration.identifier.isEmpty, !registration.owner.isEmpty, registration.sequence > 0 else { throw StoreIssue.invalidRequest }
                if let row = try Row.fetchOne(db, sql: "SELECT owner, sequence FROM migration_registrations WHERE identifier=?", arguments: [registration.identifier]) {
                    let owner: String = row["owner"], sequence: Int64 = row["sequence"]
                    guard owner == registration.owner, sequence == Int64(registration.sequence) else { throw StoreIssue.operationConflict }
                    continue
                }
                let last = try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM migration_registrations") ?? 0
                guard last >= 0, last < Int64(UInt32.max), Int64(registration.sequence) == last + 1 else { throw StoreIssue.operationConflict }
                try db.execute(sql: "INSERT INTO migration_registrations VALUES(?, ?, ?)", arguments: [registration.identifier, registration.owner, Int64(registration.sequence)])
            }
        }
    }
}
