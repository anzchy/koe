import Foundation
import GRDB
import CryptoKit
import KoeDownload

// Only actor-private value-producing reads/writes escape this wrapper. GRDB's
// serialized queue and its rows/connections never enter the public contract.
final class LibraryDatabase: @unchecked Sendable {
    private let queue: DatabaseQueue
    private let root: LibraryRootLease
    private let damageLock = NSLock()
    private var damageFound = false

    // One sticky flag belongs to this live database instance. A new open builds
    // a new instance and verifies it again; close/release is always permitted.
    func requireUsable() throws {
        damageLock.lock(); let stopped = damageFound; damageLock.unlock()
        guard !stopped else { throw StoreIssue.storageUnavailable }
    }
    func recordFailure(_ error: any Error) {
        guard LibraryIntegrity.isDamage(error) else { return }
        damageLock.lock(); damageFound = true; damageLock.unlock()
    }
    private func checked<Value>(_ body: () throws -> Value) throws -> Value {
        try requireUsable()
        do { return try body() }
        catch { recordFailure(error); throw error }
    }
    private func read<Value>(_ body: (Database) throws -> Value) throws -> Value {
        try checked { try root.validate(); return try queue.read(body) }
    }
    private func write<Value>(requireIdentity: Bool = true, _ body: (Database) throws -> Value) throws -> Value {
        try checked {
            try queue.write { db in
                try root.validate(requireIdentity: requireIdentity)
                // Detect even damage in a table the intended write won't touch.
                // Run before the body's first mutation, not midway through its
                // deferred-constraint updates. Preserve the existing transaction.
                try LibraryIntegrity.requireIntact(db)
                return try body(db)
            }
        }
    }
    init(root: LibraryRootLease, create: Bool) throws {
        self.root = root
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.prepareDatabase { _ in try root.validate(requireIdentity: !create) }
        queue = try DatabaseQueue(path: root.databasePath, configuration: configuration)
        do {
            if !create {
                try read { db in
                    try Self.checkHeader(db, libraryID: root.reference.libraryID)
                    try LibraryIntegrity.requireIntact(db)
                }
            }
            try checked {
                try queue.writeWithoutTransaction { db in
                    try root.validate(requireIdentity: !create)
                    try LibraryIntegrity.requireIntact(db)
                    try db.execute(sql: "PRAGMA journal_mode = DELETE")
                    try db.execute(sql: "PRAGMA synchronous = FULL")
                }
            }
            if create {
                try write(requireIdentity: false) { db in
                    try root.validate(requireIdentity: false)
                    try Self.createV1(db, libraryID: root.reference.libraryID)
                }
            }
        } catch { try? queue.close(); throw error }
    }
    func close() { try? queue.close() }
    func validatedRead<Value: Sendable>(_ body: (Database) throws -> Value) throws -> Value {
        try read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            return try body(db)
        }
    }
    func validatedWrite<Value: Sendable>(_ body: (Database) throws -> Value) throws -> Value {
        try write { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            let value = try body(db)
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            return value
        }
    }
    func validate() throws {
        try read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            try LibraryIntegrity.requireIntact(db)
        }
    }
    static func key<D: StoreIDDomain>(_ id: StoreID<D>) -> String { id.rawValue.uuidString.lowercased() }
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
    // Read-only reuse point for C7's classifier. Its caller holds the library
    // lease (or the verified backup handle within that lease); never export db.
    static func validateRecoveryHeader(_ db: Database, libraryID: LibraryID) throws {
        try checkHeader(db, libraryID: libraryID)
    }
    // Metadata must keep its SQLite storage class. Typed Row subscripts use
    // try! and even String? may trap or coerce a non-TEXT value. Missing columns
    // and invalid storage are controlled metadata refusal, not physical damage.
    private static func headerText(_ row: Row, _ column: String) throws -> String {
        guard row.hasColumn(column),
              case .string(let value) = try row.decode(DatabaseValue.self, forColumn: column).storage else {
            throw StoreIssue.storageUnavailable
        }
        return value
    }
    private static func headerInteger(_ row: Row, _ column: String) throws -> Int64 {
        guard row.hasColumn(column),
              case .int64(let value) = try row.decode(DatabaseValue.self, forColumn: column).storage else {
            throw StoreIssue.storageUnavailable
        }
        return value
    }
    private static func checkHeader(_ db: Database, libraryID: LibraryID, catalog: [LibraryBusinessMigration]? = nil) throws {
        guard try Int.fetchOne(db, sql: "PRAGMA user_version") == 1 else { throw StoreIssue.unsupportedVersion }
        let tables = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN
                ('library_header','logical_recordings','recording_sources','local_copies','registration_operations','migration_registrations')
            """)
        guard tables == 6 else { throw StoreIssue.storageUnavailable }
        guard let row = try Row.fetchOne(db, sql: "SELECT library_id, schema_version FROM library_header WHERE singleton=1") else { throw StoreIssue.storageUnavailable }
        let stored = try headerText(row, "library_id"), version = try headerInteger(row, "schema_version")
        guard stored == key(libraryID) else { throw StoreIssue.rootIdentityMismatch }
        guard version == 1 else { throw StoreIssue.unsupportedVersion }
        guard let initial = try Row.fetchOne(db, sql: "SELECT owner, sequence FROM migration_registrations WHERE identifier='c1.initial.v1'") else { throw StoreIssue.storageUnavailable }
        let owner = try headerText(initial, "owner"), sequence = try headerInteger(initial, "sequence")
        guard owner == "C1", sequence == 1 else { throw StoreIssue.storageUnavailable }
        try checkBusinessHeader(db, catalog: catalog ?? knownBusinessMigrations)
    }
    private static let registeredColumns = """
        o.operation_id, o.attempt_id, o.recording_id, r.title,
            s.source_id, s.verified_serial, s.original_name, s.recorded_time, s.byte_count AS source_bytes,
            c.copy_id, c.relative_path, c.byte_count AS copy_bytes, c.sha256, c.evidence
        """
    private static let registeredJoins = """
        JOIN logical_recordings r ON r.recording_id=o.recording_id
        JOIN recording_sources s ON s.source_id=o.source_id
        JOIN local_copies c ON c.copy_id=o.copy_id
        """
    private func load(_ db: Database, predicate: String, arguments: StatementArguments) throws -> RegisteredRecording? {
        try Row.fetchOne(db, sql: """
            SELECT \(Self.registeredColumns)
            FROM registration_operations o
            \(Self.registeredJoins)
            WHERE \(predicate) ORDER BY o.rowid DESC LIMIT 1
            """, arguments: arguments).map(registered)
    }
    // The only reading of a registered row, for one recording and for the list.
    private func registered(_ row: Row) throws -> RegisteredRecording {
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
        try read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            return try load(db, predicate: "o.recording_id=?", arguments: [Self.key(id)])
        }
    }
    // One query for the whole library, then metadata-only file checks outside the
    // read transaction. Uses the same latest registration as recording(_:).
    func recordingSummaries() throws -> [LibraryRecordingSummary] {
        let listed = try validatedRead { db in
            try Row.fetchAll(db, sql: """
                SELECT \(Self.registeredColumns)
                FROM (SELECT max(rowid) AS latest FROM registration_operations GROUP BY recording_id) l
                JOIN registration_operations o ON o.rowid=l.latest
                \(Self.registeredJoins)
                """).map { try registered($0).registration }
        }
        var files = try root.audioFileStates(listed.map(\.copy))
        // Receipts are read only for the few files that have a second name.
        let doubled = files.indices.filter { files[$0].hasSecondName }
        if !doubled.isEmpty {
            var receipts: [CopyID: DownloadPublicationReceipt] = [:]
            for index in doubled { receipts[listed[index].copy.id] = publicationReceipt(for: listed[index].copy) }
            let checked = try root.audioFileStates(doubled.map { listed[$0].copy }, receipts: receipts)
            for (index, file) in zip(doubled, checked) { files[index] = file }
        }
        return zip(listed, files).map { value, file in
            LibraryRecordingSummary(id: value.recordingID, title: value.title, originalName: value.source.originalName,
                                    recordedTime: value.source.recordedTime, byteCount: value.copy.byteCount, fileState: file.state)
        }
    }
    func registration(_ id: OperationID) throws -> RegisteredRecording? {
        try read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            return try load(db, predicate: "o.operation_id=?", arguments: [Self.key(id)])
        }
    }
    func register(_ request: CompleteCopyRegistration, inspected: LibraryInspectedFile,
                  observation: (@Sendable (LibraryRegistrationObservation) -> Void)? = nil) throws -> RegisteredRecording {
        try validatedWrite { db in
            try registerWithinTransaction(request, inspected: inspected, db: db, observation: observation)
        }
    }
    func registerWithinTransaction(_ request: CompleteCopyRegistration, inspected: LibraryInspectedFile, db: Database,
                  observation: (@Sendable (LibraryRegistrationObservation) -> Void)? = nil) throws -> RegisteredRecording {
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
    func registeredWithinTransaction(_ operation: OperationID, db: Database) throws -> RegisteredRecording? {
        try load(db, predicate: "o.operation_id=?", arguments: [Self.key(operation)])
    }
    func managedCopyLocation(_ copy: LibraryCopy) -> URL { root.reference.location.appendingPathComponent(copy.relativePath.value) }
    func managedDownloadDirectory() throws -> ManagedPublicationDirectory {
        try root.validate()
        return try ManagedPublicationDirectory(existing: LibraryLayout(root: root.reference).audioDirectory) { [root = self.root] in try root.validate() }
    }
    var rootReferenceID: LibraryID { root.reference.libraryID }
    func inspectDownloadPart(_ receipt: DownloadPublicationReceipt, unpublished: Bool) throws -> LibraryInspectedFile {
        try root.inspectDownloadReceipt(receipt, published: false, requireUnpublished: unpublished)
    }
    func inspectDownloadPublished(_ receipt: DownloadPublicationReceipt, cooperateWithCancellation: Bool = false) throws -> LibraryInspectedFile {
        try root.inspectDownloadReceipt(receipt, published: true, requireUnpublished: false, cooperateWithCancellation: cooperateWithCancellation)
    }
    func inspectExistingDownloadCopy(_ copy: LibraryCopy, cooperateWithCancellation: Bool = false) throws -> LibraryCopyInspection {
        try root.inspectExistingDownloadCopy(copy, cooperateWithCancellation: cooperateWithCancellation)
    }
    func candidates(_ source: RecordingSource) throws -> [LibraryCandidate] {
        try candidateRows(serial: source.verifiedSerial, name: source.originalName,
                          times: (source.recordedTime, source.recordedTime), bytes: source.byteCount,
                          cooperateWithCancellation: false)
    }
    // Internal value-only query seam. Keeping C3's target DTO out of this
    // central file lets the sole owner integrate independent C4 DDL separately.
    func candidateRows(serial: String, name: String, times: (String, String), bytes: UInt64,
                               cooperateWithCancellation: Bool) throws -> [LibraryCandidate] {
        if cooperateWithCancellation { try Task.checkCancellation() }
        return try read { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.recording_id, c.copy_id, max(o.rowid) AS last_operation
                FROM local_copies c JOIN recording_sources s ON s.source_id=c.source_id
                JOIN registration_operations o ON o.copy_id=c.copy_id
                WHERE s.verified_serial=? AND s.original_name=? AND s.recorded_time IN (?,?) AND s.byte_count=?
                GROUP BY c.recording_id, c.copy_id ORDER BY c.copy_id
                """, arguments: [serial, name, times.0, times.1, Int64(bytes)])
            return try rows.map { row in
                if cooperateWithCancellation { try Task.checkCancellation() }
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
        try write { db in
            try root.validate(); try Self.checkHeader(db, libraryID: root.reference.libraryID)
            for registration in registrations {
                guard !registration.identifier.isEmpty, !registration.owner.isEmpty, registration.sequence > 0 else { throw StoreIssue.invalidRequest }
                if let row = try Row.fetchOne(db, sql: "SELECT owner, sequence FROM migration_registrations WHERE identifier=?", arguments: [registration.identifier]) {
                    let owner = try Self.headerText(row, "owner"), sequence = try Self.headerInteger(row, "sequence")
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

// The C1 file-format/user_version remains 1. Business sequences are separately
// applied, not confused with C1's declarative migration_registrations table.
// Root integrates C5 by extending ONE catalog here, never by copying its DDL.
struct LibraryBusinessMigration: Sendable {
    let registration: LibraryMigrationRegistration
    let checksum: String
    let apply: @Sendable (Database) throws -> Void
    let validate: @Sendable (Database) throws -> Void
}
extension LibraryDatabase {
    // Preserve the installed prefix of the existing C2/C5 feature entry points.
    static var businessMigrations: [LibraryBusinessMigration] { [.downloadRegistration, .retentionObservations] }
    // Known is validation authority, NOT an instruction to install every feature.
    // The real, compiled C4 DDL follows C1/C2/C5 at this integration checkpoint.
    static var knownBusinessMigrations: [LibraryBusinessMigration] {
        businessMigrations + [.taskJournal(sequence: 4)]
    }
    func ensureBusinessMigrations() throws { try upgradeBusinessMigrations(Self.businessMigrations) }
    // Called explicitly by C4's Store-owned prepare, never by library open/C5.
    func ensureTaskJournalMigrations() throws { try upgradeBusinessMigrations(Self.knownBusinessMigrations) }
    func applyBusinessMigrations(_ catalog: [LibraryBusinessMigration]) throws {
        try write { db in
            try root.validate()
            try Self.checkHeader(db, libraryID: root.reference.libraryID, catalog: catalog)
            try Self.validateCatalog(catalog)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS business_migrations (
                    identifier TEXT PRIMARY KEY NOT NULL, owner TEXT NOT NULL,
                    sequence INTEGER NOT NULL UNIQUE, checksum TEXT NOT NULL);
                """)
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM business_migrations") == 0 {
                try db.execute(sql: "INSERT INTO business_migrations VALUES('c1.initial.v1','C1',1,?)", arguments: [Self.initialBusinessChecksum])
            }
            for migration in catalog {
                let value = migration.registration
                if let row = try Row.fetchOne(db, sql: "SELECT * FROM business_migrations WHERE sequence=? OR identifier=?",
                                              arguments: [Int64(value.sequence), value.identifier]) {
                    try Self.matchMigration(row, registration: value, checksum: migration.checksum)
                    try migration.validate(db)
                    continue
                }
                let last = try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM business_migrations") ?? 0
                guard Int64(value.sequence) == last + 1 else { throw StoreIssue.operationConflict }
                if let declared = try Row.fetchOne(db, sql: "SELECT identifier, owner, sequence FROM migration_registrations WHERE sequence=? OR identifier=?",
                                                    arguments: [Int64(value.sequence), value.identifier]) {
                    let identifier = try Self.headerText(declared, "identifier"), owner = try Self.headerText(declared, "owner"), sequence = try Self.headerInteger(declared, "sequence")
                    guard identifier == value.identifier, owner == value.owner, sequence == Int64(value.sequence) else { throw StoreIssue.operationConflict }
                } else {
                    try db.execute(sql: "INSERT INTO migration_registrations VALUES(?,?,?)", arguments: [value.identifier, value.owner, Int64(value.sequence)])
                }
                try migration.apply(db)
                try migration.validate(db)
                try db.execute(sql: "INSERT INTO business_migrations VALUES(?,?,?,?)",
                               arguments: [value.identifier, value.owner, Int64(value.sequence), migration.checksum])
            }
            try root.validate()
            try Self.checkHeader(db, libraryID: root.reference.libraryID, catalog: catalog)
        }
    }
    private static var initialBusinessChecksum: String {
        SHA256.hash(data: Data("c1.initial.v1".utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func validateCatalog(_ catalog: [LibraryBusinessMigration]) throws {
        var names = Set<String>()
        for (index, entry) in catalog.enumerated() {
            let value = entry.registration
            guard value.sequence == UInt32(index + 2), !value.identifier.isEmpty, !value.owner.isEmpty,
                  names.insert(value.identifier).inserted, entry.checksum.utf8.count == 64,
                  entry.checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw StoreIssue.operationConflict }
        }
    }
    private static func matchMigration(_ row: Row, registration: LibraryMigrationRegistration, checksum: String) throws {
        let identifier = try headerText(row, "identifier"), owner = try headerText(row, "owner")
        let sequence = try headerInteger(row, "sequence"), stored = try headerText(row, "checksum")
        guard identifier == registration.identifier, owner == registration.owner, sequence == Int64(registration.sequence), stored == checksum else {
            throw StoreIssue.operationConflict
        }
    }
    // Tables without an applied entry are not an enabled feature. Reject that
    // drift rather than silently recreating/misclassifying a deleted ledger.
    private static func checkUninstalledTaskJournal(_ db: Database) throws {
        for table in C4TaskJournalSchema.tables {
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?",
                                   arguments: [table.name]) == 0 else { throw StoreIssue.storageUnavailable }
        }
    }
    private static func checkBusinessHeader(_ db: Database, catalog: [LibraryBusinessMigration]) throws {
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='business_migrations'") == 1 else {
            try checkUninstalledTaskJournal(db)
            return
        }
        try validateCatalog(catalog)
        let known = knownBusinessMigrations
        try validateCatalog(known)
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM business_migrations ORDER BY sequence")
        guard !rows.isEmpty else { throw StoreIssue.storageUnavailable }
        if rows.count > max(catalog.count, known.count) + 1 { throw StoreIssue.unsupportedVersion }
        let identifiers = try rows.map { try headerText($0, "identifier") }
        if !identifiers.contains(C4TaskJournalSchema.identifier) { try checkUninstalledTaskJournal(db) }
        for (index, row) in rows.enumerated() {
            let sequence = try headerInteger(row, "sequence")
            guard sequence == Int64(index + 1) else { throw StoreIssue.storageUnavailable }
            if index == 0 {
                try matchMigration(row, registration: .init(identifier: "c1.initial.v1", owner: "C1", sequence: 1), checksum: initialBusinessChecksum)
            } else {
                let identifier = try headerText(row, "identifier")
                // A shorter feature installation cannot stop validation of an
                // already-installed known successor. Explicit internal catalogs
                // may still exercise synthetic migrations, as before; they cannot
                // override validation of a production identifier.
                // Keep the original C2/C5 slot comparison: a renamed legacy
                // entry is metadata conflict, not a future migration. Unknown
                // successors beyond that installation prefix remain unsupported.
                guard let entry = known.first(where: { $0.registration.identifier == identifier })
                        ?? catalog.first(where: { $0.registration.identifier == identifier })
                        ?? businessMigrations.first(where: { Int64($0.registration.sequence) == sequence }) else {
                    throw StoreIssue.unsupportedVersion
                }
                try matchMigration(row, registration: entry.registration, checksum: entry.checksum)
                try entry.validate(db)
            }
            // Applied metadata must agree with its declaration as well. Unapplied
            // declarations remain declarations, not installed future versions.
            let identifier = try headerText(row, "identifier"), owner = try headerText(row, "owner")
            let declared = try Row.fetchAll(db,
                sql: "SELECT identifier, owner, sequence FROM migration_registrations WHERE identifier=? OR sequence=?",
                arguments: [identifier, sequence])
            guard declared.count == 1 else { throw StoreIssue.operationConflict }
            let declaredID = try headerText(declared[0], "identifier"), declaredOwner = try headerText(declared[0], "owner")
            let declaredSequence = try headerInteger(declared[0], "sequence")
            guard declaredID == identifier, declaredOwner == owner, declaredSequence == sequence else {
                throw StoreIssue.operationConflict
            }
        }
    }
}
