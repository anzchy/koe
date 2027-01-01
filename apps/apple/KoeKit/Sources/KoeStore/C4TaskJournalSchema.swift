import Foundation
import CryptoKit
import GRDB

// C4 owns the real DDL. The shared catalog owner supplies the actual sequence
// only after reviewed merge order is known. Nothing installs this schema here.
enum C4TaskJournalSchema {
    static let identifier = "c4.task-journal.v1"
    static let owner = "C4"

    static let tables: [(name: String, definition: String, columns: [String])] = [
        ("c4_task_batches", """
            CREATE TABLE c4_task_batches (
                batch_id TEXT PRIMARY KEY NOT NULL,
                library_id TEXT NOT NULL);
            """, ["batch_id", "library_id"]),
        ("c4_task_items", """
            CREATE TABLE c4_task_items (
                item_id TEXT PRIMARY KEY NOT NULL,
                batch_id TEXT NOT NULL REFERENCES c4_task_batches(batch_id),
                position INTEGER NOT NULL CHECK(position>=0),
                source_serial TEXT NOT NULL,
                original_name TEXT NOT NULL,
                recorded_time TEXT NOT NULL,
                expected_bytes INTEGER NOT NULL CHECK(expected_bytes>0 AND expected_bytes<=134217728),
                current_attempt_id TEXT,
                UNIQUE(batch_id,position),
                UNIQUE(item_id,expected_bytes),
                FOREIGN KEY(item_id,current_attempt_id) REFERENCES c4_task_attempts(item_id,attempt_id)
                    DEFERRABLE INITIALLY DEFERRED);
            """, ["item_id", "batch_id", "position", "source_serial", "original_name", "recorded_time",
                   "expected_bytes", "current_attempt_id"]),
        ("c4_task_attempts", """
            CREATE TABLE c4_task_attempts (
                attempt_id TEXT PRIMARY KEY NOT NULL,
                item_id TEXT NOT NULL REFERENCES c4_task_items(item_id),
                ordinal INTEGER NOT NULL CHECK(ordinal>0),
                process_epoch TEXT NOT NULL,
                historical_mode TEXT NOT NULL CHECK(historical_mode IN ('ordinary','manualRetry','forcedDownload')),
                target_bytes INTEGER NOT NULL CHECK(target_bytes>0 AND target_bytes<=134217728),
                operation_id TEXT UNIQUE,
                recording_id TEXT,
                UNIQUE(item_id,ordinal),
                UNIQUE(item_id,attempt_id),
                UNIQUE(attempt_id,target_bytes),
                FOREIGN KEY(item_id,target_bytes) REFERENCES c4_task_items(item_id,expected_bytes));
            """, ["attempt_id", "item_id", "ordinal", "process_epoch", "historical_mode", "target_bytes",
                   "operation_id", "recording_id"]),
        ("c4_task_checkpoints", """
            CREATE TABLE c4_task_checkpoints (
                attempt_id TEXT NOT NULL REFERENCES c4_task_attempts(attempt_id),
                sequence INTEGER NOT NULL CHECK(sequence>0),
                phase TEXT NOT NULL CHECK(phase IN ('waiting','connecting','receiving','awaitingCompletion',
                    'awaitingWindowEnd','validating','publishing','commitUnknown','cancelRequested','settled','interrupted')),
                effective_bytes INTEGER NOT NULL CHECK(effective_bytes>=0 AND effective_bytes<=target_bytes),
                target_bytes INTEGER NOT NULL CHECK(target_bytes>0 AND target_bytes<=134217728),
                issue_code TEXT CHECK(issue_code IS NULL OR issue_code IN ('invalidSize','invalidTransfer','invalidOgg',
                    'missingCompletion','stalled','completionTimeout','storageFailure','cancelled','staleAttempt',
                    'sendUnconfirmed','reselectRequired','stateUnknown','busy','invalidOrder')),
                PRIMARY KEY(attempt_id,sequence),
                FOREIGN KEY(attempt_id,target_bytes) REFERENCES c4_task_attempts(attempt_id,target_bytes));
            """, ["attempt_id", "sequence", "phase", "effective_bytes", "target_bytes", "issue_code"])
    ]

    static var sql: String { tables.map { $0.definition }.joined(separator: "\n") }

    static func validate(_ db: Database) throws {
        for table in tables {
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table.name))")
            guard columns.map({ (row: Row) -> String in row["name"] }) == table.columns,
                  let definition = try String.fetchOne(db,
                    sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name=?",
                    arguments: [table.name]),
                  shape(definition) == shape(table.definition) else { throw StoreIssue.storageUnavailable }
        }
    }

    private static func shape(_ sql: String) -> String {
        // Ignore formatting only outside quoted SQL. CHECK-literal whitespace
        // is semantic and must not normalize a changed phase into the expected one.
        var delimiter: Character?
        var result = ""
        for character in sql {
            if let current = delimiter {
                result.append(character)
                if character == current { delimiter = nil }
            } else if character == "'" || character == "\"" {
                delimiter = character
                result.append(character)
            } else if !character.isWhitespace && character != ";" {
                result.append(character)
            }
        }
        return result
    }
}

extension LibraryBusinessMigration {
    static func taskJournal(sequence: UInt32) -> Self {
        let sql = C4TaskJournalSchema.sql
        let checksum = SHA256.hash(data: Data(sql.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self(registration: .init(identifier: C4TaskJournalSchema.identifier,
                                       owner: C4TaskJournalSchema.owner, sequence: sequence),
                    checksum: checksum,
                    apply: { db in try db.execute(sql: sql) },
                    validate: { db in try C4TaskJournalSchema.validate(db) })
    }
}
