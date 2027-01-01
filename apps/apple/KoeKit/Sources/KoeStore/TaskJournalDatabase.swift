import Foundation
import GRDB
import KoeDownload
import KoeProtocol

private func journalID(_ value: UUID) -> String { value.uuidString.lowercased() }
private func journalUUID(_ row: Row, _ column: String) throws -> UUID {
    let value: String = row[column]
    guard let id = UUID(uuidString: value) else { throw StoreIssue.storageUnavailable }
    return id
}
private func journalOptionalUUID(_ row: Row, _ column: String) throws -> UUID? {
    let value: String? = row[column]
    guard let value else { return nil }
    guard let id = UUID(uuidString: value) else { throw StoreIssue.storageUnavailable }
    return id
}
private func journalSource(_ row: Row) throws -> TaskJournalSource {
    let size: Int64 = row["expected_bytes"]
    guard size > 0, size <= 134217728 else { throw StoreIssue.storageUnavailable }
    let serial: String = row["source_serial"], name: String = row["original_name"], time: String = row["recorded_time"]
    guard !serial.isEmpty, !name.isEmpty,
          (try? ListResponse.normalizedRecordingTime(time)) == time else { throw StoreIssue.storageUnavailable }
    return .init(verifiedSerial: serial, originalName: name, recordedTime: time, byteCount: UInt64(size))
}
private func journalEnabled(_ db: Database) throws -> Bool {
    guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='business_migrations'") == 1 else { return false }
    return try Int.fetchOne(db, sql: "SELECT count(*) FROM business_migrations WHERE identifier='c4.task-journal.v1'") == 1
}
private func journalItem(_ db: Database, batch: BatchID, item: ItemID, library: LibraryID) throws -> Row {
    guard try journalEnabled(db),
          let row = try Row.fetchOne(db, sql: """
            SELECT i.* FROM c4_task_items i JOIN c4_task_batches b ON i.batch_id=b.batch_id
            WHERE i.item_id=? AND b.batch_id=? AND b.library_id=?
            """, arguments: [journalID(item.rawValue), journalID(batch.rawValue), journalID(library.rawValue)]) else {
        throw StoreIssue.operationConflict
    }
    return row
}

extension LibraryDatabase {
    func taskJournalValidateRetry(_ batch: BatchID, item: TaskJournalItemSeed,
                                 previous: DownloadTerminalRetryContext, library: LibraryID) throws {
        guard previous.journalConfirmed, !previous.physicalSaved,
              previous.journalSequence > 0, previous.journalSequence < UInt64(Int64.max),
              let history = try taskJournalHistory(batch, library: library),
              let stored = history.items.first(where: { $0.id == item.id }), stored.source == item.source,
              stored.currentAttemptID?.rawValue == previous.attemptID,
              let attempt = stored.attempts.last, attempt.id.rawValue == previous.attemptID,
              attempt.processEpoch == previous.processEpoch,
              attempt.operationID?.rawValue == previous.operationID,
              let last = attempt.checkpoints.last, last.sequence == previous.journalSequence + 1,
              last.effectiveBytes == previous.receivedBytes,
              previous.targetBytes == item.source.byteCount else { throw StoreIssue.operationConflict }
        // A selection may have relied on earlier attempts too; review them again.
        guard try taskJournalUnpublishedAttempts(stored.attempts.dropLast(), source: stored.source,
                                                 batch: batch, library: library) != nil else { throw StoreIssue.operationConflict }
        if let operation = previous.operationID {
            let review = try downloadLocalReview(OperationID(operation))
            guard let resolution = review.resolution, resolution.operationID.rawValue == operation,
                  resolution.attemptID.rawValue == previous.attemptID,
                  resolution.state != .registered, resolution.state != .savedPendingRegistration else { throw StoreIssue.operationConflict }
            if previous.preparedComplete {
                guard review.retainedUnpublished != nil else { throw StoreIssue.operationConflict }
            } else {
                guard review.receiptObservation == .noReceiptForBoundIntent else {
                    throw StoreIssue.operationConflict
                }
            }
        } else {
            // Positive Queue custody proves that no strict complete material or
            // physical copy existed; no nil inference.
            guard !previous.preparedComplete,
                  last.phase == .settled || last.phase == .interrupted else { throw StoreIssue.operationConflict }
            // C2 was entered but gave the Queue no operation: it refused before its
            // intent, or that return was lost. Only C2's own rows can tell.
            if previous.c2Began {
                guard try taskJournalUnpublishedAttempts([attempt], source: stored.source,
                                                         batch: batch, library: library) != nil else { throw StoreIssue.operationConflict }
            }
        }
    }

    func taskJournalCreateBatch(_ batch: BatchID, items: [TaskJournalItemSeed], library: LibraryID) throws {
        try validatedWrite { db in
            guard try journalEnabled(db) else { throw StoreIssue.invalidRequest }
            let key = journalID(batch.rawValue)
            if let existing = try Row.fetchOne(db, sql: "SELECT * FROM c4_task_batches WHERE batch_id=?", arguments: [key]) {
                let existingLibrary: String = existing["library_id"]
                let rows = try Row.fetchAll(db, sql: "SELECT * FROM c4_task_items WHERE batch_id=? ORDER BY position", arguments: [key])
                guard existingLibrary == journalID(library.rawValue), rows.count == items.count else { throw StoreIssue.operationConflict }
                for (index, row) in rows.enumerated() {
                    let position: Int64 = row["position"]
                    guard position == Int64(index), try journalUUID(row, "item_id") == items[index].id.rawValue,
                          try journalSource(row) == items[index].source else { throw StoreIssue.operationConflict }
                }
                return
            }
            try db.execute(sql: "INSERT INTO c4_task_batches VALUES(?,?)", arguments: [key, journalID(library.rawValue)])
            for (position, item) in items.enumerated() {
                try db.execute(sql: """
                    INSERT INTO c4_task_items(item_id,batch_id,position,source_serial,original_name,recorded_time,expected_bytes)
                    VALUES(?,?,?,?,?,?,?)
                    """, arguments: [journalID(item.id.rawValue), key, position, item.source.verifiedSerial,
                                      item.source.originalName, item.source.recordedTime, Int64(item.source.byteCount)])
            }
        }
    }

    func taskJournalStart(_ binding: TaskJournalAttemptBinding, item: TaskJournalItemSeed,
                          mode: DownloadRegistrationMode, replacing: AttemptID?, library: LibraryID,
                          reviewed: DownloadTerminalRetryContext? = nil,
                          cold: TaskJournalColdReference? = nil,
                          connecting: DownloadLifecycleCheckpoint? = nil) throws {
        try validatedWrite { db in
            let current = try journalItem(db, batch: binding.batchID, item: binding.itemID, library: library)
            let currentID = try journalOptionalUUID(current, "current_attempt_id")
            guard currentID == replacing?.rawValue, try journalSource(current) == item.source else { throw StoreIssue.operationConflict }
            let itemKey = journalID(binding.itemID.rawValue)
            let count = try Int64.fetchOne(db, sql: "SELECT count(*) FROM c4_task_attempts WHERE item_id=?", arguments: [itemKey]) ?? 0
            let ordinal = try Int64.fetchOne(db, sql: "SELECT max(ordinal) FROM c4_task_attempts WHERE item_id=?", arguments: [itemKey]) ?? 0
            guard count == ordinal, ordinal >= 0, ordinal < Int64.max else { throw StoreIssue.storageUnavailable }
            if let currentID {
                guard let old = try Row.fetchOne(db, sql: "SELECT * FROM c4_task_attempts WHERE item_id=? AND attempt_id=?", arguments: [itemKey, journalID(currentID)]),
                      let last = try Row.fetchOne(db, sql: "SELECT phase,sequence FROM c4_task_checkpoints WHERE attempt_id=? ORDER BY sequence DESC LIMIT 1", arguments: [journalID(currentID)]) else { throw StoreIssue.storageUnavailable }
                let oldOrdinal: Int64 = old["ordinal"], operation: String? = old["operation_id"], phase: String = last["phase"]
                // Conservative core boundary. Replacing an operation-bound owner
                // requires the later terminal/C2/localReview consumer, not nil.
                guard oldOrdinal == ordinal else { throw StoreIssue.operationConflict }
                if let cold {
                    let sequence: Int64 = last["sequence"]
                    guard cold.item == binding.itemID, cold.batch == binding.batchID,
                          cold.attempt.rawValue == currentID, sequence == Int64(cold.sequence),
                          try journalUUID(old, "process_epoch") == cold.epoch,
                          operation == cold.operation.map({ journalID($0.rawValue) }) else { throw StoreIssue.operationConflict }
                } else if let reviewed {
                    let sequence: Int64 = last["sequence"]
                    guard reviewed.journalConfirmed, !reviewed.physicalSaved, currentID == reviewed.attemptID,
                          try journalUUID(old, "process_epoch") == reviewed.processEpoch,
                          operation == reviewed.operationID.map(journalID),
                          sequence == Int64(reviewed.journalSequence + 1) else { throw StoreIssue.operationConflict }
                } else {
                    guard operation == nil, phase == "settled" || phase == "interrupted" else { throw StoreIssue.operationConflict }
                }
            } else { guard ordinal == 0 else { throw StoreIssue.storageUnavailable } }
            let attempt = journalID(binding.attemptID.rawValue)
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM c4_task_attempts WHERE attempt_id=?", arguments: [attempt]) == 0 else { throw StoreIssue.operationConflict }
            try db.execute(sql: """
                INSERT INTO c4_task_attempts(attempt_id,item_id,ordinal,process_epoch,historical_mode,target_bytes)
                VALUES(?,?,?,?,?,?)
                """, arguments: [attempt, itemKey, ordinal + 1, journalID(binding.processEpoch), mode.rawValue, Int64(binding.targetBytes)])
            try db.execute(sql: "INSERT INTO c4_task_checkpoints(attempt_id,sequence,phase,effective_bytes,target_bytes) VALUES(?,1,'waiting',0,?)",
                           arguments: [attempt, Int64(binding.targetBytes)])
            if let connecting {
                guard connecting.itemID == binding.runtimeItemID, connecting.attemptID == binding.attemptID.rawValue,
                      connecting.processEpoch == binding.processEpoch, connecting.sequence == 2,
                      connecting.phase == .connecting, connecting.effectiveBytes == 0,
                      connecting.targetBytes == binding.targetBytes, connecting.operationID == nil,
                      connecting.registration == nil, connecting.issue == nil else { throw StoreIssue.operationConflict }
                try db.execute(sql: "INSERT INTO c4_task_checkpoints(attempt_id,sequence,phase,effective_bytes,target_bytes) VALUES(?,2,'connecting',0,?)", arguments: [attempt, Int64(binding.targetBytes)])
            }
            try db.execute(sql: "UPDATE c4_task_items SET current_attempt_id=? WHERE item_id=?", arguments: [attempt, itemKey])
        }
    }

    func taskJournalRecord(_ value: DownloadLifecycleCheckpoint, binding: TaskJournalAttemptBinding,
                           recording: RecordingID?, library: LibraryID) throws {
        try validatedWrite { db in
            let item = try journalItem(db, batch: binding.batchID, item: binding.itemID, library: library)
            guard try journalOptionalUUID(item, "current_attempt_id") == binding.attemptID.rawValue else { throw StoreIssue.operationConflict }
            let attemptKey = journalID(binding.attemptID.rawValue)
            guard let attempt = try Row.fetchOne(db, sql: "SELECT * FROM c4_task_attempts WHERE attempt_id=? AND item_id=?", arguments: [attemptKey, journalID(binding.itemID.rawValue)]),
                  let last = try Row.fetchOne(db, sql: "SELECT * FROM c4_task_checkpoints WHERE attempt_id=? ORDER BY sequence DESC LIMIT 1", arguments: [attemptKey]) else { throw StoreIssue.storageUnavailable }
            let target: Int64 = attempt["target_bytes"], sequence: Int64 = last["sequence"], bytes: Int64 = last["effective_bytes"], phase: String = last["phase"]
            let operation = try journalOptionalUUID(attempt, "operation_id")
            let oldRecording = try journalOptionalUUID(attempt, "recording_id")
            let ordinal: Int64 = attempt["ordinal"]
            let lastOrdinal = try Int64.fetchOne(db, sql: "SELECT max(ordinal) FROM c4_task_attempts WHERE item_id=?", arguments: [journalID(binding.itemID.rawValue)])
            guard try journalUUID(attempt, "process_epoch") == binding.processEpoch,
                  ordinal == lastOrdinal, target == Int64(binding.targetBytes),
                  target == Int64(try journalSource(item).byteCount), sequence > 0, sequence < Int64.max,
                  bytes >= 0, bytes <= target,
                  value.sequence == UInt64(sequence + 1), value.effectiveBytes >= UInt64(bytes),
                  phase != "settled", phase != "interrupted",
                  operation == nil || value.operationID == nil || operation == value.operationID,
                  oldRecording == nil || recording == nil || oldRecording == recording?.rawValue else { throw StoreIssue.operationConflict }
            try db.execute(sql: "UPDATE c4_task_attempts SET operation_id=?, recording_id=? WHERE attempt_id=?",
                           arguments: [(operation ?? value.operationID).map(journalID), (oldRecording ?? recording?.rawValue).map(journalID), attemptKey])
            try db.execute(sql: "INSERT INTO c4_task_checkpoints VALUES(?,?,?,?,?,?)",
                           arguments: [attemptKey, Int64(value.sequence), value.phase.rawValue, Int64(value.effectiveBytes),
                                       Int64(value.targetBytes), try value.issue.map(TaskJournalIssueCodec.encode)])
        }
    }

    // Registration comes from C1's rows, not from the journal. A cancellation only
    // finishes an item when C2 holds no published or possibly published file for it.
    // reconcile() also marks an intent without a receipt pendingReview. Nothing was
    // published for that one, so it must not reopen a confirmed cancellation.
    func taskJournalBatches(library: LibraryID) throws -> [TaskJournalBatchSummary] {
        try validatedRead { db in
            guard try journalEnabled(db) else { return [] }
            return try Row.fetchAll(db, sql: """
                SELECT batch_id, library_id, count(*) AS items, sum(registered) AS registered,
                    sum(cancelled AND NOT registered) AS cancelled
                FROM (SELECT b.rowid AS batch_order, b.batch_id, b.library_id,
                        EXISTS(SELECT 1 FROM c4_task_attempts a JOIN registration_operations o ON o.attempt_id=a.attempt_id
                            WHERE a.item_id=i.item_id) AS registered,
                        coalesce((SELECT k.phase='settled' AND k.issue_code='cancelled' FROM c4_task_checkpoints k
                            WHERE k.attempt_id=i.current_attempt_id ORDER BY k.sequence DESC LIMIT 1), 0)
                        AND NOT EXISTS(SELECT 1 FROM c4_task_attempts a JOIN download_registration_handoffs h ON h.attempt_id=a.attempt_id
                            WHERE a.item_id=i.item_id AND (h.state IN ('receiptDurable','savedPendingRegistration')
                                OR (h.state='pendingReview' AND h.receipt_json IS NOT NULL))) AS cancelled
                    FROM c4_task_batches b JOIN c4_task_items i ON i.batch_id=b.batch_id)
                GROUP BY batch_order ORDER BY batch_order DESC
                """).map { row in
                guard try journalUUID(row, "library_id") == library.rawValue else { throw StoreIssue.operationConflict }
                return TaskJournalBatchSummary(id: BatchID(try journalUUID(row, "batch_id")), itemCount: row["items"],
                                               registeredCount: row["registered"], cancelledCount: row["cancelled"])
            }
        }
    }

    func taskJournalHistory(_ batch: BatchID, library: LibraryID) throws -> TaskJournalBatchHistory? {
        try validatedRead { db in
            guard try journalEnabled(db) else { return nil }
            guard let stored = try Row.fetchOne(db, sql: "SELECT * FROM c4_task_batches WHERE batch_id=?", arguments: [journalID(batch.rawValue)]) else { return nil }
            guard try journalUUID(stored, "library_id") == library.rawValue else { throw StoreIssue.operationConflict }
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM c4_task_items WHERE batch_id=? ORDER BY position", arguments: [journalID(batch.rawValue)])
            var items: [TaskJournalItemHistory] = []
            for (position, item) in rows.enumerated() {
                let actualPosition: Int64 = item["position"]
                guard actualPosition == Int64(position) else { throw StoreIssue.storageUnavailable }
                let id = ItemID(try journalUUID(item, "item_id")), source = try journalSource(item)
                let current = try journalOptionalUUID(item, "current_attempt_id")
                let attempts = try Row.fetchAll(db, sql: "SELECT * FROM c4_task_attempts WHERE item_id=? ORDER BY ordinal", arguments: [journalID(id.rawValue)])
                var history: [TaskJournalAttemptHistory] = []
                for (index, row) in attempts.enumerated() {
                    let ordinal: Int64 = row["ordinal"], target: Int64 = row["target_bytes"], mode: String = row["historical_mode"]
                    guard ordinal == Int64(index + 1), target == Int64(source.byteCount), let historicalMode = DownloadRegistrationMode(rawValue: mode) else { throw StoreIssue.storageUnavailable }
                    let attemptID = AttemptID(try journalUUID(row, "attempt_id"))
                    let checkpoints = try Row.fetchAll(db, sql: "SELECT * FROM c4_task_checkpoints WHERE attempt_id=? ORDER BY sequence", arguments: [journalID(attemptID.rawValue)])
                    var values: [TaskJournalCheckpointHistory] = [], previous: Int64 = 0
                    for (offset, checkpoint) in checkpoints.enumerated() {
                        let sequence: Int64 = checkpoint["sequence"], bytes: Int64 = checkpoint["effective_bytes"], size: Int64 = checkpoint["target_bytes"], rawPhase: String = checkpoint["phase"], rawIssue: String? = checkpoint["issue_code"]
                        guard sequence == Int64(offset + 1), bytes >= previous, bytes <= target, size == target,
                              let phase = DownloadLifecyclePhase(rawValue: rawPhase) else { throw StoreIssue.storageUnavailable }
                        values.append(.init(sequence: UInt64(sequence), phase: phase, effectiveBytes: UInt64(bytes), targetBytes: UInt64(size), issue: try rawIssue.map(TaskJournalIssueCodec.decode)))
                        previous = bytes
                    }
                    guard !values.isEmpty, values[0].phase == .waiting, values[0].effectiveBytes == 0 else { throw StoreIssue.storageUnavailable }
                    history.append(.init(id: attemptID, ordinal: UInt64(ordinal), processEpoch: try journalUUID(row, "process_epoch"), historicalMode: historicalMode,
                                         operationID: try journalOptionalUUID(row, "operation_id").map { OperationID($0) },
                                         recordingID: try journalOptionalUUID(row, "recording_id").map { RecordingID($0) }, checkpoints: values, registration: nil))
                }
                guard current == history.last?.id.rawValue else { throw StoreIssue.storageUnavailable }
                items.append(.init(id: id, position: UInt64(position), source: source, currentAttemptID: current.map { AttemptID($0) }, attempts: history))
            }
            return .init(id: batch, libraryID: library, items: items)
        }
    }
}

// Closed persistence codec for the existing non-RawRepresentable P1 issue type.
// No diagnostics based on String(describing:), and unknown stored values fail.
enum TaskJournalIssueCodec {
    static let pairs: [(String, DownloadIssue)] = [
        ("invalidSize", .invalidSize), ("invalidTransfer", .invalidTransfer), ("invalidOgg", .invalidOgg),
        ("missingCompletion", .missingCompletion), ("stalled", .stalled), ("completionTimeout", .completionTimeout),
        ("storageFailure", .storageFailure), ("cancelled", .cancelled), ("staleAttempt", .staleAttempt),
        ("sendUnconfirmed", .sendUnconfirmed), ("reselectRequired", .reselectRequired),
        ("stateUnknown", .stateUnknown), ("busy", .busy), ("invalidOrder", .invalidOrder)
    ]
    static func encode(_ issue: DownloadIssue) throws -> String {
        guard let value = pairs.first(where: { $0.1 == issue }) else { throw StoreIssue.invalidRequest }
        return value.0
    }
    static func decode(_ value: String) throws -> DownloadIssue {
        guard let pair = pairs.first(where: { $0.0 == value }) else { throw StoreIssue.storageUnavailable }
        return pair.1
    }
}
