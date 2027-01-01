import Foundation
import Testing
import GRDB
@testable import KoeStore

private enum C4SQLProbeAbort: Error { case expected }

private struct C4SQLProbeDirectory {
    let root: URL
    let database: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("koe-c4-sql-" + UUID().uuidString,
                                                                            isDirectory: true)
        database = root.appendingPathComponent("probe.sqlite")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
    }
    func open() throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        return try DatabaseQueue(path: database.path, configuration: configuration)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func c4SQLSeed(_ db: Database) throws {
    try db.execute(sql: C4TaskJournalSchema.sql)
    try db.execute(sql: "INSERT INTO c4_task_batches VALUES('batch','synthetic-library')")
    for (item, position) in [("first", 0), ("second", 1)] {
        try db.execute(sql: """
            INSERT INTO c4_task_items(item_id,batch_id,position,source_serial,original_name,recorded_time,expected_bytes)
            VALUES(?,'batch',?,'synthetic-source','synthetic-name','synthetic-time',73)
            """, arguments: [item, position])
    }
    try db.execute(sql: """
        INSERT INTO c4_task_attempts(attempt_id,item_id,ordinal,process_epoch,historical_mode,target_bytes)
        VALUES('old','first',1,'process-one','ordinary',73),
              ('new','first',2,'process-two','manualRetry',73),
              ('other','second',1,'process-one','ordinary',73)
        """)
    try db.execute(sql: """
        INSERT INTO c4_task_checkpoints(attempt_id,sequence,phase,effective_bytes,target_bytes)
        VALUES('old',1,'receiving',40,73),('new',1,'connecting',0,73)
        """)
    try db.execute(sql: "UPDATE c4_task_items SET current_attempt_id='new' WHERE item_id='first'")
}

// Deliberate unregistered-schema probes in an isolated real SQLite file. They
// are NOT KoeLibrary public migration/recovery tests and do not consume a
// reserved business sequence or claim production C4 integration is GREEN.
@Suite(.serialized, .storeExecutor) struct C4TaskJournalSQLProbeTests {
    @Test func realFileReopenPreservesOrderAndSeparateAttemptCheckpoints() throws {
        let fixture = try C4SQLProbeDirectory()
        defer { fixture.remove() }
        let sentinel = Data([0x43, 0x34, 0x00, 0xff])
        let artifact = fixture.root.appendingPathComponent("synthetic-sentinel.bin")
        try sentinel.write(to: artifact, options: .withoutOverwriting)
        let writer = try fixture.open()
        try writer.write { db in try c4SQLSeed(db); try C4TaskJournalSchema.validate(db) }
        try writer.close()
        let reader = try fixture.open()
        defer { try? reader.close() }
        let order = try reader.read { db in
            try String.fetchAll(db, sql: "SELECT item_id FROM c4_task_items ORDER BY position")
        }
        let attempts = try reader.read { db in
            try String.fetchAll(db, sql: "SELECT attempt_id FROM c4_task_attempts WHERE item_id='first' ORDER BY ordinal")
        }
        let oldBytes = try reader.read { db in
            try Int.fetchOne(db, sql: "SELECT effective_bytes FROM c4_task_checkpoints WHERE attempt_id='old'")
        }
        let currentBytes = try reader.read { db in
            try Int.fetchOne(db, sql: """
                SELECT c.effective_bytes FROM c4_task_items i
                JOIN c4_task_checkpoints c ON c.attempt_id=i.current_attempt_id WHERE i.item_id='first'
                """)
        }
        #expect(order == ["first", "second"] && attempts == ["old", "new"])
        #expect(oldBytes == 40 && currentBytes == 0)
        #expect(try Data(contentsOf: artifact) == sentinel)
    }

    @Test func constraintsRejectCrossItemPointerDuplicateOrderAndInvalidBytes() throws {
        let fixture = try C4SQLProbeDirectory()
        defer { fixture.remove() }
        let queue = try fixture.open()
        defer { try? queue.close() }
        try queue.write { db in try c4SQLSeed(db) }
        let invalid = [
            "UPDATE c4_task_items SET current_attempt_id='other' WHERE item_id='first'",
            "INSERT INTO c4_task_items VALUES('third','batch',0,'s','n','t',73,NULL)",
            "INSERT INTO c4_task_attempts VALUES('duplicate','first',1,'p','ordinary',73,NULL,NULL)",
            "INSERT INTO c4_task_checkpoints VALUES('new',2,'receiving',74,73,NULL)",
            "INSERT INTO c4_task_checkpoints VALUES('new',2,'receiving',0,72,NULL)"
        ]
        for sql in invalid {
            var rejected = false
            do { try queue.write { db in try db.execute(sql: sql) } }
            catch let error as DatabaseError { rejected = error.resultCode == .SQLITE_CONSTRAINT }
            catch { Issue.record("Unexpected non-constraint probe failure") }
            #expect(rejected)
        }
        let pointer = try queue.read { db in
            try String.fetchOne(db, sql: "SELECT current_attempt_id FROM c4_task_items WHERE item_id='first'")
        }
        #expect(pointer == "new")
    }

    @Test func failedRealTransactionDoesNotLeavePartialProbeTables() throws {
        let fixture = try C4SQLProbeDirectory()
        defer { fixture.remove() }
        let queue = try fixture.open()
        defer { try? queue.close() }
        do {
            try queue.write { db -> Void in
                try db.execute(sql: C4TaskJournalSchema.sql)
                throw C4SQLProbeAbort.expected
            }
            Issue.record("Probe transaction unexpectedly committed")
        } catch { #expect(error is C4SQLProbeAbort) }
        let count = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name LIKE 'c4_task_%'")
        }
        #expect(count == 0)
    }

    @Test func validatorRejectsColumnOrLiteralDriftWithoutReportingRawSQL() throws {
        for columnDrift in [true, false] {
            let fixture = try C4SQLProbeDirectory()
            defer { fixture.remove() }
            let queue = try fixture.open()
            defer { try? queue.close() }
            let ddl = columnDrift ? C4TaskJournalSchema.sql : C4TaskJournalSchema.sql
                .replacingOccurrences(of: "'commitUnknown'", with: "'commit Unknown'")
            try queue.write { db in
                try db.execute(sql: ddl)
                if columnDrift {
                    try db.execute(sql: "ALTER TABLE c4_task_attempts ADD COLUMN unexpected TEXT")
                }
            }
            do {
                try queue.read { db in try C4TaskJournalSchema.validate(db) }
                Issue.record("Probe schema drift was not rejected")
            } catch { #expect(error as? StoreIssue == .storageUnavailable) }
        }
    }
}
