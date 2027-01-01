import Foundation
import CryptoKit
import GRDB
import KoeProtocol
import KoeDownload

// A point-in-time local observation, never a publication/retry/deletion permit.
// A nil retainedUnpublished means unknown (or already registered), NOT absent or
// safe to send. These snapshots are not persisted authorization or live handles.
public struct DownloadRegistrationRetainedUnpublishedPart: Sendable {
    public let part: ManagedRelativePath
    public let object: DownloadFileObjectIdentity
}
// Receipt presence for the exact decoded intent, not transport authorization.
public enum DownloadRegistrationReceiptObservation: Equatable, Sendable {
    case unknown, noReceiptForBoundIntent, receiptPresent
}
public struct DownloadRegistrationLocalReview: Sendable {
    public let resolution: DownloadRegistrationResolution?
    public let retainedUnpublished: DownloadRegistrationRetainedUnpublishedPart?
    public let receiptObservation: DownloadRegistrationReceiptObservation
}
// What C2 and C1 durably hold for one attempt at this moment. It is history,
// never permission: noBoundOperation means both tables were validated and
// neither names the attempt, while unknown means that C2 is not installed.
// A bound intent carries C2's runtime item ID, not C4's stable ItemID.
public enum DownloadRegistrationAttemptReview: Sendable {
    case unknown
    case noBoundOperation(AttemptID)
    case bound(intent: DownloadRegistrationIntent, review: DownloadRegistrationLocalReview)
    case registered(RegisteredRecording)
}

// Storage operations only: no publication, cleanup, card I/O, queue advancement,
// or choice of the later transport-side synchronous/asynchronous hook signature.
public struct DownloadRegistrationHandoff: Sendable {
    private let library: KoeLibrary
    private let observer: ManagedPublicationObserver?
    public init(library: KoeLibrary, observer: ManagedPublicationObserver? = nil) { self.library = library; self.observer = observer }
    public func persistIntent(_ intent: DownloadRegistrationIntent) async throws {
        observer?(.intentBefore, intent.operationID.rawValue)
        try await library.withValidatedDatabase { db in
            try db.validateDownloadIntent(intent)
            try db.ensureBusinessMigrations()
            try db.persistDownloadIntent(intent)
        }
        observer?(.intentAfter, intent.operationID.rawValue)
    }
    public func persistValidatedReceipt(_ receipt: DownloadPublicationReceipt) async throws {
        observer?(.receiptBefore, receipt.intent.operationID.rawValue)
        try await library.withValidatedDatabase { db in
            try db.validateReceiptValues(receipt)
            try db.persistDownloadReceipt(receipt)
        }
        observer?(.receiptAfter, receipt.intent.operationID.rawValue)
    }
    public func resolution(for operation: OperationID) async throws -> DownloadRegistrationResolution? {
        try await library.withValidatedDatabase { db in
            return try db.downloadResolution(operation)
        }
    }
    // Unlike reconcile(), this never changes state, installs schema, registers,
    // publishes, deletes, emits completion, or restores an old authorization.
    public func localReview(for operation: OperationID) async throws -> DownloadRegistrationLocalReview {
        try await library.withValidatedDatabase { db in try db.downloadLocalReview(operation) }
    }
    // Same read-only rules, for a caller whose journal may not know whether an
    // operation was bound. Do not cache the answer as a retry permit: consumers
    // repeat downloadAttemptReview in the library turn that writes.
    public func localReview(forAttempt attempt: AttemptID) async throws -> DownloadRegistrationAttemptReview {
        try await library.withValidatedDatabase { db in try db.downloadAttemptReview(attempt) }
    }
    // Normal completion is scoped to exactly one bound operation. Only explicit
    // reopen recovery scans historical handoffs and records recovered=true.
    public func commit(_ operation: OperationID) async throws -> DownloadRegistrationResolution {
        try await library.withValidatedDatabase { db in
            try db.reconcileDownload(operation, recovered: false, observer: observer)
        }
    }
    public func reconcile() async throws -> [DownloadRegistrationResolution] {
        try await library.withValidatedDatabase { db in
            return try db.reconcileDownloads(observer: observer)
        }
    }
}

extension LibraryBusinessMigration {
    static var downloadRegistration: Self {
        let sql = """
            CREATE TABLE download_registration_handoffs (
                operation_id TEXT PRIMARY KEY NOT NULL,
                attempt_id TEXT NOT NULL UNIQUE,
                library_id TEXT NOT NULL,
                intent_json BLOB NOT NULL,
                intent_checksum TEXT NOT NULL,
                receipt_json BLOB,
                receipt_checksum TEXT,
                part_path TEXT UNIQUE,
                target_path TEXT UNIQUE,
                state TEXT NOT NULL CHECK(state IN ('intended','receiptDurable','savedPendingRegistration','registered','pendingReview')),
                recovered INTEGER NOT NULL DEFAULT 0 CHECK(recovered IN (0,1)),
                registered_operation_id TEXT REFERENCES registration_operations(operation_id),
                CHECK((receipt_json IS NULL AND receipt_checksum IS NULL AND part_path IS NULL AND target_path IS NULL)
                   OR (receipt_json IS NOT NULL AND receipt_checksum IS NOT NULL AND part_path IS NOT NULL AND target_path IS NOT NULL)),
                CHECK((state='registered') = (registered_operation_id IS NOT NULL)));
            """
        return Self(registration: .init(identifier: "c2.download-registration.v1", owner: "C2", sequence: 2),
            checksum: c2Digest(Data(sql.utf8)), apply: { db in try db.execute(sql: sql) }, validate: { db in
                let expected = ["operation_id", "attempt_id", "library_id", "intent_json", "intent_checksum", "receipt_json", "receipt_checksum",
                                "part_path", "target_path", "state", "recovered", "registered_operation_id"]
                let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(download_registration_handoffs)")
                guard columns.map({ (row: Row) -> String in row["name"] }) == expected else { throw StoreIssue.storageUnavailable }
                guard let definition = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'"),
                      c2SQLShape(definition) == c2SQLShape(sql) else { throw StoreIssue.storageUnavailable }
            })
    }
}
private func c2SQLShape(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
        .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}
private func c2Digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
private func c2Encode<Value: Encodable>(_ value: Value) throws -> Data {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    guard data.count <= 65_536 else { throw StoreIssue.invalidRequest }
    return data
}
private func c2Decode<Value: Decodable>(_ type: Value.Type, data: Data, checksum: String) throws -> Value {
    guard data.count <= 65_536, c2Digest(data) == checksum,
          let value = try? JSONDecoder().decode(type, from: data) else { throw StoreIssue.storageUnavailable }
    return value
}
private func c2Metadata(_ source: RecordingSource) throws -> RecordingEntry {
    try KoeLibrary.validateSource(source)
    let encoded = try Frame(command: 0x0043, body: Data("1,\(source.originalName),\(source.recordedTime),\(source.byteCount);".utf8)).encoded()
    let values = try ListResponse.decode(notifications: [encoded], independentCount: 1)
    guard values.count == 1, let result = values.first else { throw StoreIssue.invalidRequest }
    return result
}
private func c2SameSource(_ first: RecordingSource, _ second: RecordingSource) throws -> Bool {
    let a = try c2Metadata(first), b = try c2Metadata(second)
    return first.verifiedSerial == second.verifiedSerial && a.originalName == b.originalName
        && a.recordedTime == b.recordedTime && a.byteCount == b.byteCount
}
private struct C2StoredHandoff: Sendable {
    let intent: DownloadRegistrationIntent
    let receipt: DownloadPublicationReceipt?
    let state: DownloadRegistrationState
    let recovered: Bool
}
private enum C2AttemptBinding: Sendable {
    case notInstalled, absent
    case handoff(DownloadRegistrationIntent)
    case registered(RegisteredRecording)
}

extension LibraryDatabase {
    fileprivate func validateDownloadIntent(_ intent: DownloadRegistrationIntent) throws {
        guard intent.libraryID == rootReferenceID else { throw StoreIssue.rootIdentityMismatch }
        let selection = intent.selection
        guard selection.independentCount > 0, selection.independentCount <= UInt32(ReceiveLimits.maximumListCount),
              selection.independentCount == selection.observedCount, selection.matchingTargets == 1 else { throw StoreIssue.invalidRequest }
        do { _ = try c2Metadata(intent.source) } catch { throw StoreIssue.invalidRequest }
    }
    private func storedDownload(_ operation: OperationID, db: Database) throws -> C2StoredHandoff? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM download_registration_handoffs WHERE operation_id=?", arguments: [Self.key(operation)]) else { return nil }
        let data: Data = row["intent_json"], digest: String = row["intent_checksum"]
        let intent = try c2Decode(DownloadRegistrationIntent.self, data: data, checksum: digest)
        let op: String = row["operation_id"], attempt: String = row["attempt_id"], library: String = row["library_id"], state: String = row["state"]
        let recovered: Int = row["recovered"], registration: String? = row["registered_operation_id"]
        guard op == Self.key(intent.operationID), attempt == Self.key(intent.attemptID), library == Self.key(intent.libraryID),
              let parsed = DownloadRegistrationState(rawValue: state), (0...1).contains(recovered),
              (parsed == .registered) == (registration != nil), registration == nil || registration == op else { throw StoreIssue.storageUnavailable }
        try validateDownloadIntent(intent)
        let receiptData: Data? = row["receipt_json"], receiptDigest: String? = row["receipt_checksum"]
        let part: String? = row["part_path"], destination: String? = row["target_path"]
        var receipt: DownloadPublicationReceipt?
        if let receiptData, let receiptDigest {
            let decoded = try c2Decode(DownloadPublicationReceipt.self, data: receiptData, checksum: receiptDigest)
            guard decoded.intent == intent, decoded.part.value == part, decoded.proposedCopy.relativePath.value == destination else { throw StoreIssue.storageUnavailable }
            try validateReceiptValues(decoded)
            receipt = decoded
        } else if receiptData != nil || receiptDigest != nil || part != nil || destination != nil { throw StoreIssue.storageUnavailable }
        return C2StoredHandoff(intent: intent, receipt: receipt, state: parsed, recovered: recovered == 1)
    }
    func persistDownloadIntent(_ intent: DownloadRegistrationIntent) throws {
        try validateDownloadIntent(intent)
        let data = try c2Encode(intent)
        try validatedWrite { db in
            if let old = try storedDownload(intent.operationID, db: db) {
                guard old.intent == intent else { throw StoreIssue.operationConflict }; return
            }
            if let prior = try registeredWithinTransaction(intent.operationID, db: db) {
                guard prior.registration.attemptID == intent.attemptID,
                      prior.registration.recordingID == intent.recordingID,
                      try c2SameSource(prior.registration.source, intent.source) else { throw StoreIssue.operationConflict }
            }
            guard try String.fetchOne(db, sql: "SELECT operation_id FROM download_registration_handoffs WHERE attempt_id=?",
                                      arguments: [Self.key(intent.attemptID)]) == nil,
                  try String.fetchOne(db, sql: "SELECT operation_id FROM registration_operations WHERE attempt_id=? AND operation_id!=?",
                                      arguments: [Self.key(intent.attemptID), Self.key(intent.operationID)]) == nil else { throw StoreIssue.operationConflict }
            try db.execute(sql: """
                INSERT INTO download_registration_handoffs(operation_id,attempt_id,library_id,intent_json,intent_checksum,state)
                VALUES(?,?,?,?,?,'intended')
                """, arguments: [Self.key(intent.operationID), Self.key(intent.attemptID), Self.key(intent.libraryID), data, c2Digest(data)])
        }
    }
    fileprivate func validateReceiptValues(_ receipt: DownloadPublicationReceipt) throws {
        try validateDownloadIntent(receipt.intent)
        let copy = receipt.proposedCopy, part = receipt.part.value.split(separator: "/"), target = copy.relativePath.value.split(separator: "/")
        guard part.count == 2, target.count == 2, part[0] == "audio", target[0] == "audio",
              part[1].hasPrefix(".partial-"), !target[1].hasPrefix("."), target[1].hasSuffix(".ogg"), receipt.part != copy.relativePath,
              copy.byteCount == receipt.intent.source.byteCount, copy.sha256.utf8.count == 64,
              copy.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw StoreIssue.invalidRequest }
    }
    func persistDownloadReceipt(_ receipt: DownloadPublicationReceipt) throws {
        try validateReceiptValues(receipt)
        let data = try c2Encode(receipt)
        // Never create a retroactive receipt by discovering a published file.
        let prior = try validatedRead { db -> C2StoredHandoff? in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return nil }
            return try storedDownload(receipt.intent.operationID, db: db)
        }
        guard let prior, prior.intent == receipt.intent else { throw StoreIssue.operationConflict }
        if let existing = prior.receipt {
            guard existing == receipt else { throw StoreIssue.operationConflict }; return
        }
        let file = try inspectDownloadPart(receipt, unpublished: true)
        let original = try verifyReceiptDisposition(receipt)
        try validatedWrite { db in
            guard let current = try storedDownload(receipt.intent.operationID, db: db), current.intent == receipt.intent,
                  current.receipt == nil, current.state == .intended else { throw StoreIssue.operationConflict }
            try file.validate(); try original?.validate()
            let op = Self.key(receipt.intent.operationID)
            guard try String.fetchOne(db, sql: "SELECT operation_id FROM download_registration_handoffs WHERE part_path=? OR target_path=?",
                                      arguments: [receipt.part.value, receipt.proposedCopy.relativePath.value]) == nil else { throw StoreIssue.operationConflict }
            try db.execute(sql: """
                UPDATE download_registration_handoffs SET receipt_json=?,receipt_checksum=?,part_path=?,target_path=?,state='receiptDurable'
                WHERE operation_id=?
                """, arguments: [data,c2Digest(data),receipt.part.value,receipt.proposedCopy.relativePath.value,op])
            try file.validate(); try original?.validate()
        }
    }
    private func dispositionRegistration(_ receipt: DownloadPublicationReceipt, db: Database) throws -> CompleteCopyRegistration {
        let intent = receipt.intent
        switch receipt.disposition {
        case .publishNew, .preserveDifferentContent:
            try validateNewAttribution(receipt, db: db)
            let title = try String.fetchOne(db, sql: "SELECT recording_id FROM logical_recordings WHERE recording_id=?", arguments: [Self.key(intent.recordingID)]) == nil ? intent.title : nil
            return CompleteCopyRegistration(operationID: intent.operationID, attemptID: intent.attemptID,
                recordingID: intent.recordingID, source: intent.source, copy: receipt.proposedCopy, title: title)
        case .reuseVerifiedOriginal(let id, let copy):
            let old = try uniquelyAttributedOriginal(receipt, recordingID: id, copyID: copy.id, db: db)
            guard old.copy == copy, receipt.proposedCopy.id != copy.id,
                  receipt.proposedCopy.relativePath != copy.relativePath else { throw StoreIssue.operationConflict }
            return CompleteCopyRegistration(operationID: intent.operationID, attemptID: intent.attemptID,
                recordingID: id, source: old.source, copy: copy)
        case .replaceConfirmedUnusable(let id, let previous, _):
            let old = try uniquelyAttributedOriginal(receipt, recordingID: id, copyID: previous, db: db)
            guard receipt.proposedCopy.id != previous, receipt.proposedCopy.relativePath != old.copy.relativePath else { throw StoreIssue.operationConflict }
            return CompleteCopyRegistration(operationID: intent.operationID, attemptID: intent.attemptID,
                recordingID: id, source: old.source, copy: receipt.proposedCopy)
        }
    }
    private func validateNewAttribution(_ receipt: DownloadPublicationReceipt, db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.operation_id FROM registration_operations o JOIN recording_sources s ON s.source_id=o.source_id
            JOIN local_copies c ON c.copy_id=o.copy_id
            WHERE s.verified_serial=? AND s.byte_count=? AND c.sha256=? AND o.operation_id!=?
            """, arguments: [receipt.intent.source.verifiedSerial,Int64(receipt.proposedCopy.byteCount),receipt.proposedCopy.sha256,Self.key(receipt.intent.operationID)])
        var matches = Set<RecordingID>()
        for row in rows {
            let string: String = row["operation_id"]
            guard let uuid = UUID(uuidString: string), let old = try registeredWithinTransaction(OperationID(uuid), db: db) else { throw StoreIssue.storageUnavailable }
            if try c2SameSource(old.registration.source, receipt.intent.source) { matches.insert(old.registration.recordingID) }
        }
        // A unique attributable original requires an explicit reuse/replace
        // receipt; an ambiguous set cannot be arbitrarily merged into one ID.
        guard matches.count != 1, !matches.contains(receipt.intent.recordingID) else { throw StoreIssue.operationConflict }
    }
    private func uniquelyAttributedOriginal(_ receipt: DownloadPublicationReceipt, recordingID: RecordingID,
                                            copyID: CopyID, db: Database) throws -> CompleteCopyRegistration {
        // Canonical metadata + digest is evidence for THIS disposition, never a
        // permanent UNIQUE key. Ambiguous logical attribution cannot be merged.
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.operation_id FROM registration_operations o JOIN recording_sources s ON s.source_id=o.source_id
            JOIN local_copies c ON c.copy_id=o.copy_id WHERE s.verified_serial=? AND s.byte_count=? AND c.sha256=?
            """, arguments: [receipt.intent.source.verifiedSerial, Int64(receipt.proposedCopy.byteCount),receipt.proposedCopy.sha256])
        var recordings = Set<RecordingID>(), selected: CompleteCopyRegistration?
        for row in rows {
            let string: String = row["operation_id"]
            guard let uuid = UUID(uuidString: string), let old = try registeredWithinTransaction(OperationID(uuid), db: db) else { throw StoreIssue.storageUnavailable }
            let value = old.registration
            if try c2SameSource(value.source, receipt.intent.source) {
                recordings.insert(value.recordingID)
                if value.recordingID == recordingID && value.copy.id == copyID { selected = value }
            }
        }
        guard recordings == Set([recordingID]), let selected else { throw StoreIssue.operationConflict }
        return selected
    }
    private func verifyReceiptDisposition(_ receipt: DownloadPublicationReceipt) throws -> LibraryInspectedFile? {
        switch receipt.disposition {
        case .publishNew, .preserveDifferentContent:
            try validatedRead { try validateNewAttribution(receipt, db: $0) }
            return nil
        case .reuseVerifiedOriginal, .replaceConfirmedUnusable:
            let registration = try validatedRead { try dispositionRegistration(receipt, db: $0) }
            switch receipt.disposition {
            case .reuseVerifiedOriginal:
                guard case .verified(let original) = try inspectReusableDownloadCopy(registration.copy) else { throw StoreIssue.invalidCompleteFile }
                return original
            case .replaceConfirmedUnusable(let id, let previous, let reason):
                let old = try validatedRead { try uniquelyAttributedOriginal(receipt, recordingID: id, copyID: previous, db: $0) }
                switch (reason, try inspectReusableDownloadCopy(old.copy)) {
                case (.missing, .missing), (.damaged, .damaged): return nil
                default: throw StoreIssue.invalidCompleteFile
                }
            default: return nil
            }
        }
    }
    func downloadLocalReview(_ operation: OperationID) throws -> DownloadRegistrationLocalReview {
        try validatedRead { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1,
                  let current = try storedDownload(operation, db: db) else {
                return DownloadRegistrationLocalReview(resolution: nil, retainedUnpublished: nil, receiptObservation: .unknown)
            }
            // The existing committed lookup/identity checks remain authoritative.
            let resolution = try resolutionValue(current, db: db)
            let receiptObservation: DownloadRegistrationReceiptObservation
            if current.receipt != nil {
                receiptObservation = .receiptPresent
            } else if current.state == .intended || current.state == .pendingReview, resolution.registered == nil {
                // reconcile() marks a receipt-less intent pendingReview. The managed
                // policy publishes only after its receipt is durable, so nothing
                // was published; savedPendingRegistration claims a copy instead.
                receiptObservation = .noReceiptForBoundIntent
            } else {
                receiptObservation = .unknown
            }
            guard resolution.state != .registered,
                  current.state == .receiptDurable || current.state == .pendingReview,
                  let receipt = current.receipt else {
                return DownloadRegistrationLocalReview(resolution: resolution, retainedUnpublished: nil, receiptObservation: receiptObservation)
            }
            do {
                // Reuse C2's exact receipt/object/length/digest/Ogg/root checks,
                // including target absence and sole retained name. No second
                // receipt decoder or filesystem validation authority is created.
                let inspected = try inspectDownloadPart(receipt, unpublished: true)
                try inspected.validate()
                return DownloadRegistrationLocalReview(resolution: resolution,
                    retainedUnpublished: .init(part: receipt.part, object: receipt.partObject), receiptObservation: receiptObservation)
            } catch {
                // Missing part, unexpected target/alias, drift or unavailable
                // evidence cannot become a positive unpublished observation.
                return DownloadRegistrationLocalReview(resolution: resolution, retainedUnpublished: nil, receiptObservation: receiptObservation)
            }
        }
    }
    // Synchronous so that a consumer can ask again in the same library actor
    // turn that then writes. It opens its own reads: call it before
    // validatedWrite, never inside a validatedRead or validatedWrite closure.
    func downloadAttemptReview(_ attempt: AttemptID) throws -> DownloadRegistrationAttemptReview {
        let binding = try validatedRead { db in try attemptBinding(attempt, db: db) }
        switch binding {
        case .notInstalled: return .unknown
        case .absent: return .noBoundOperation(attempt)
        case .registered(let value): return .registered(value)
        case .handoff(let intent):
            // Receipt, part and committed-identity checks stay in localReview.
            let review = try downloadLocalReview(intent.operationID)
            guard let resolution = review.resolution, resolution.operationID == intent.operationID,
                  resolution.attemptID == attempt else { throw StoreIssue.storageUnavailable }
            if let registered = resolution.registered { return .registered(registered) }
            return .bound(intent: intent, review: review)
        }
    }
    private func attemptBinding(_ attempt: AttemptID, db: Database) throws -> C2AttemptBinding {
        let key = Self.key(attempt)
        let committed = try String.fetchAll(db, sql: "SELECT operation_id FROM registration_operations WHERE attempt_id=?",
                                            arguments: [key]).map { try coherentRegistration($0, db: db) }
        guard committed.count <= 1 else { throw StoreIssue.operationConflict }
        guard try handoffInstalled(db) else {
            if let value = committed.first { return .registered(value) }
            return .notInstalled
        }
        let bound = try String.fetchAll(db, sql: "SELECT operation_id FROM download_registration_handoffs WHERE attempt_id=?",
                                        arguments: [key]).map { try coherentHandoff($0, db: db) }
        guard bound.count <= 1 else { throw StoreIssue.operationConflict }
        if let intent = bound.first?.intent {
            guard committed.allSatisfy({ $0.registration.operationID == intent.operationID }) else { throw StoreIssue.operationConflict }
            return .handoff(intent)
        }
        if let value = committed.first {
            // This operation must not also be a handoff of another attempt.
            guard try storedDownload(value.registration.operationID, db: db) == nil else { throw StoreIssue.operationConflict }
            return .registered(value)
        }
        // Absence is a claim about every row. One whose key disagrees with its
        // own stored request could be hiding this attempt, so check them all.
        for operation in try String.fetchAll(db, sql: "SELECT operation_id FROM download_registration_handoffs") {
            guard try coherentHandoff(operation, db: db).intent.attemptID != attempt else { throw StoreIssue.storageUnavailable }
        }
        for operation in try String.fetchAll(db, sql: "SELECT operation_id FROM registration_operations") {
            guard try coherentRegistration(operation, db: db).registration.attemptID != attempt else { throw StoreIssue.storageUnavailable }
        }
        return .absent
    }
    // The shared header check validates C2's table only when the ledger lists
    // it. A table without its ledger row is a partial schema, not an empty one.
    private func handoffInstalled(_ db: Database) throws -> Bool {
        func exists(_ table: String) throws -> Bool {
            try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?", arguments: [table]) == 1
        }
        let identifier = LibraryBusinessMigration.downloadRegistration.registration.identifier
        let applied = try exists("business_migrations")
            && Int.fetchOne(db, sql: "SELECT count(*) FROM business_migrations WHERE identifier=?", arguments: [identifier]) == 1
        guard try exists("download_registration_handoffs") == applied else { throw StoreIssue.storageUnavailable }
        return applied
    }
    private func coherentHandoff(_ operation: String, db: Database) throws -> C2StoredHandoff {
        guard let id = UUID(uuidString: operation),
              let stored = try storedDownload(OperationID(id), db: db) else { throw StoreIssue.storageUnavailable }
        return stored
    }
    // C1's own lookup, plus agreement with the request C1 stored beside it.
    private func coherentRegistration(_ operation: String, db: Database) throws -> RegisteredRecording {
        guard let id = UUID(uuidString: operation),
              let value = try registeredWithinTransaction(OperationID(id), db: db),
              let data = try Data.fetchOne(db, sql: "SELECT request_json FROM registration_operations WHERE operation_id=?", arguments: [operation]),
              let request = try? JSONDecoder().decode(CompleteCopyRegistration.self, from: data),
              request.operationID == value.registration.operationID,
              request.attemptID == value.registration.attemptID else { throw StoreIssue.storageUnavailable }
        return value
    }
    func downloadResolution(_ operation: OperationID) throws -> DownloadRegistrationResolution? {
        try validatedRead { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return nil }
            guard let current = try storedDownload(operation, db: db) else { return nil }
            return try resolutionValue(current, db: db)
        }
    }
    private func resolutionValue(_ current: C2StoredHandoff, db: Database) throws -> DownloadRegistrationResolution {
        let registered = try registeredWithinTransaction(current.intent.operationID, db: db)
        if let registered {
            try matchCommitted(registered.registration, handoff: current, db: db)
            return .init(operationID: current.intent.operationID, attemptID: current.intent.attemptID,
                         state: .registered, registered: registered, recovered: current.recovered)
        }
        guard current.state != .registered else { throw StoreIssue.storageUnavailable }
        return .init(operationID: current.intent.operationID, attemptID: current.intent.attemptID, state: current.state, recovered: current.recovered)
    }
    private func matchCommitted(_ record: CompleteCopyRegistration, handoff: C2StoredHandoff, db: Database) throws {
        guard record.operationID == handoff.intent.operationID, record.attemptID == handoff.intent.attemptID,
              try c2SameSource(record.source, handoff.intent.source) else { throw StoreIssue.operationConflict }
        if let receipt = handoff.receipt {
            let expectedID: RecordingID, expectedCopy: LibraryCopy
            switch receipt.disposition {
            case .publishNew, .preserveDifferentContent:
                expectedID = handoff.intent.recordingID; expectedCopy = receipt.proposedCopy
                guard record.source == handoff.intent.source else { throw StoreIssue.operationConflict }
            case .reuseVerifiedOriginal(let id, let copy): expectedID = id; expectedCopy = copy
            case .replaceConfirmedUnusable(let id, _, _): expectedID = id; expectedCopy = receipt.proposedCopy
            }
            guard record.recordingID == expectedID, record.copy == expectedCopy else { throw StoreIssue.operationConflict }
        } else {
            guard record.recordingID == handoff.intent.recordingID else { throw StoreIssue.operationConflict }
        }
    }
    func reconcileDownloads(observer: ManagedPublicationObserver? = nil) throws -> [DownloadRegistrationResolution] {
        let operations: [OperationID] = try validatedRead { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return [] }
            return try String.fetchAll(db, sql: "SELECT operation_id FROM download_registration_handoffs ORDER BY rowid").map {
                guard let id = UUID(uuidString: $0) else { throw StoreIssue.storageUnavailable }; return OperationID(id)
            }
        }
        return try operations.map { try reconcileDownload($0, recovered: true, observer: observer) }
    }
    func reconcileDownload(_ operation: OperationID, recovered: Bool, observer: ManagedPublicationObserver? = nil) throws -> DownloadRegistrationResolution {
        guard let current = try validatedRead({ try storedDownload(operation, db: $0) }) else { throw StoreIssue.storageUnavailable }
        // A previously committed result wins even if a later file-health
        // check is unavailable. Do not re-register or downgrade the copy.
        let committed = try validatedRead { db -> Bool in
            guard let value = try registeredWithinTransaction(operation, db: db) else { return false }
            try matchCommitted(value.registration, handoff: current, db: db); return true
        }
        if committed {
            return try setDownloadState(current, state: .registered, recovered: current.recovered || (recovered && current.state != .registered))
        }
        guard let receipt = current.receipt else { return try setDownloadState(current, state: .pendingReview, recovered: false) }
        let inspected: LibraryInspectedFile
        do {
            switch receipt.disposition {
            case .reuseVerifiedOriginal:
                guard let original = try verifyReceiptDisposition(receipt) else { throw StoreIssue.invalidCompleteFile }
                inspected = original
            case .replaceConfirmedUnusable:
                _ = try verifyReceiptDisposition(receipt)
                inspected = try inspectDownloadPublished(receipt)
            default: inspected = try inspectDownloadPublished(receipt)
            }
        } catch {
            // Includes complete unpublished part: never link/publish here.
            return try setDownloadState(current, state: .pendingReview, recovered: false)
        }
        _ = try setDownloadState(current, state: .savedPendingRegistration, recovered: false)
        do {
            let committed = try validatedWrite { db in
                guard let latest = try storedDownload(operation, db: db), latest.intent == current.intent,
                      latest.receipt == receipt else { throw StoreIssue.operationConflict }
                let request = try dispositionRegistration(receipt, db: db)
                if case .replaceConfirmedUnusable(let id, let previous, let reason) = receipt.disposition {
                    let old = try uniquelyAttributedOriginal(receipt, recordingID: id, copyID: previous, db: db)
                    switch (reason, try inspectExistingDownloadCopy(old.copy)) {
                    case (.missing, .missing), (.damaged, .damaged): break
                    default: throw StoreIssue.invalidCompleteFile
                    }
                }
                let registered = try registerWithinTransaction(request, inspected: inspected, db: db)
                try db.execute(sql: "UPDATE download_registration_handoffs SET state='registered',recovered=?,registered_operation_id=? WHERE operation_id=?",
                               arguments: [recovered ? 1 : 0,Self.key(operation),Self.key(operation)])
                try inspected.validate()
                observer?(.transactionBeforeCommit, operation.rawValue)
                return DownloadRegistrationResolution(operationID: operation, attemptID: current.intent.attemptID,
                    state: .registered, registered: registered, recovered: recovered)
            }
            // queue.write has REALLY committed. Killing here loses the
            // Store return, not the transaction: operation lookup resolves it.
            observer?(.transactionCommitted, operation.rawValue)
            return committed
        } catch {
            // The physical copy is still complete and never deleted. SQL
            // errors do not become a false unsaved/cancelled result.
            return try setDownloadState(current, state: .savedPendingRegistration, recovered: false)
        }
    }
    private func setDownloadState(_ current: C2StoredHandoff, state: DownloadRegistrationState, recovered: Bool) throws -> DownloadRegistrationResolution {
        if current.state == state && current.recovered == recovered {
            return try validatedRead { db in
                guard let latest = try storedDownload(current.intent.operationID, db: db),
                      latest.intent == current.intent, latest.receipt == current.receipt,
                      latest.state == state, latest.recovered == recovered else { throw StoreIssue.operationConflict }
                return try resolutionValue(latest, db: db)
            }
        }
        return try validatedWrite { db in
            guard let latest = try storedDownload(current.intent.operationID, db: db), latest.intent == current.intent,
                  latest.receipt == current.receipt else { throw StoreIssue.operationConflict }
            let op = Self.key(current.intent.operationID)
            var chosen = state
            let recoveredResult = recovered || latest.recovered
            if latest.state == .savedPendingRegistration && state == .pendingReview {
                // Later file health is separate from the settled physical-save
                // fact, even before a logical recording/copy row can be linked.
                chosen = .savedPendingRegistration
            }
            // Commit-unknown is resolved from the operation in this SAME write
            // transaction, never downgraded by an error/cancel path's plan.
            if let committed = try registeredWithinTransaction(current.intent.operationID, db: db) {
                try matchCommitted(committed.registration, handoff: latest, db: db)
                chosen = .registered
            } else if latest.state == .registered { throw StoreIssue.storageUnavailable }
            try db.execute(sql: "UPDATE download_registration_handoffs SET state=?,recovered=?,registered_operation_id=? WHERE operation_id=?",
                           arguments: [chosen.rawValue, recoveredResult ? 1 : 0, chosen == .registered ? op : nil,op])
            guard let updated = try storedDownload(current.intent.operationID, db: db) else { throw StoreIssue.storageUnavailable }
            return try resolutionValue(updated, db: db)
        }
    }
}


struct DownloadDispositionSelection: Sendable {
    let disposition: DownloadPublicationDisposition
    let physical: ManagedPublicationDisposition
    let validateOriginal: (@Sendable () throws -> Void)?
}
extension LibraryDatabase {
    // For the metadata-only list. No receipt, or an unreadable one, explains nothing:
    // the file then stays in review instead of failing the whole list.
    func publicationReceipt(for copy: LibraryCopy) -> DownloadPublicationReceipt? {
        try? validatedRead { db -> DownloadPublicationReceipt? in
            guard try handoffInstalled(db),
                  let operation = try String.fetchOne(db, sql: "SELECT operation_id FROM download_registration_handoffs WHERE target_path=?",
                                                      arguments: [copy.relativePath.value]),
                  let id = UUID(uuidString: operation) else { return nil }
            return try storedDownload(OperationID(id), db: db)?.receipt
        }
    }
    func inspectReusableDownloadCopy(_ copy: LibraryCopy, cooperateWithCancellation: Bool = false) throws -> LibraryCopyInspection {
        do { return try inspectExistingDownloadCopy(copy, cooperateWithCancellation: cooperateWithCancellation) }
        catch StoreIssue.linkedObject {
            // A previous completed C2 publication may still have its receipt-
            // bound redundant name. Never relax the general multilink guard.
            let receipts: [DownloadPublicationReceipt] = try validatedRead { db in
                try String.fetchAll(db, sql: "SELECT operation_id FROM download_registration_handoffs WHERE target_path=?", arguments: [copy.relativePath.value]).compactMap {
                    guard let id = UUID(uuidString: $0) else { throw StoreIssue.storageUnavailable }
                    return try storedDownload(OperationID(id), db: db)?.receipt
                }
            }
            guard receipts.count == 1, let receipt = receipts.first, receipt.proposedCopy == copy else { throw StoreIssue.linkedObject }
            return .verified(try inspectDownloadPublished(receipt, cooperateWithCancellation: cooperateWithCancellation))
        }
    }
    // Outstanding receipt-backed/unknown local outcomes must be reconciled by
    // C2, not hidden as an empty C3 inventory that invites another card request.
    // Only small intent/receipt metadata is read; no file or state is changed.
    // Excluded attempts were positively reviewed by the caller in this same turn.
    func candidateTargetRequiresReview(serial: String, name: String, normalizedTime: String, bytes: UInt64,
                                       excluding reviewed: Set<AttemptID> = []) throws -> Bool {
        try validatedRead { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return false }
            let operations = try String.fetchAll(db, sql: """
                SELECT operation_id FROM download_registration_handoffs
                WHERE state IN ('receiptDurable','savedPendingRegistration','pendingReview') ORDER BY rowid
                """)
            for operation in operations {
                try Task.checkCancellation()
                guard let uuid = UUID(uuidString: operation), let stored = try storedDownload(OperationID(uuid), db: db) else { throw StoreIssue.storageUnavailable }
                let source = stored.intent.source
                guard source.verifiedSerial == serial, source.originalName == name, source.byteCount == bytes,
                      try ListResponse.normalizedRecordingTime(source.recordedTime) == normalizedTime else { continue }
                if reviewed.contains(stored.intent.attemptID) { continue }
                // Commit-unknown is checked against C2's real registered result;
                // reading this observation never performs reconciliation itself.
                if try resolutionValue(stored, db: db).state != .registered { return true }
            }
            return false
        }
    }
    // Read-only C3 projection evidence. Reuse C2's checked receipt decoder and
    // committed-result binding; this neither changes disposition nor grants I/O.
    func candidateReplacementPredecessors(_ candidate: LibraryCandidate) throws -> [CopyID] {
        try validatedRead { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return [] }
            let operations = try String.fetchAll(db, sql: """
                SELECT o.operation_id FROM registration_operations o
                JOIN download_registration_handoffs h ON h.operation_id=o.operation_id
                WHERE o.copy_id=? AND o.recording_id=? AND h.state='registered' ORDER BY o.rowid
                """, arguments: [Self.key(candidate.copy.id), Self.key(candidate.recordingID)])
            var previous = Set<CopyID>()
            for operation in operations {
                try Task.checkCancellation()
                guard let uuid = UUID(uuidString: operation),
                      let stored = try storedDownload(OperationID(uuid), db: db),
                      let committed = try registeredWithinTransaction(stored.intent.operationID, db: db) else { throw StoreIssue.storageUnavailable }
                try matchCommitted(committed.registration, handoff: stored, db: db)
                guard committed.registration.recordingID == candidate.recordingID,
                      committed.registration.copy == candidate.copy else { throw StoreIssue.operationConflict }
                guard let receipt = stored.receipt else { continue } // legacy committed fact is not replacement proof
                if case .replaceConfirmedUnusable(let id, let copy, _) = receipt.disposition {
                    guard id == candidate.recordingID, copy != candidate.copy.id else { throw StoreIssue.operationConflict }
                    previous.insert(copy)
                }
            }
            return Array(previous)
        }
    }
    func selectDownloadDisposition(_ intent: DownloadRegistrationIntent, proposed: LibraryCopy) throws -> DownloadDispositionSelection {
        try validateDownloadIntent(intent)
        let candidates: [CompleteCopyRegistration] = try validatedRead { db in
            let ids = try String.fetchAll(db, sql: "SELECT o.operation_id FROM registration_operations o JOIN recording_sources s ON s.source_id=o.source_id WHERE s.verified_serial=? AND s.byte_count=? ORDER BY o.rowid DESC", arguments: [intent.source.verifiedSerial,Int64(intent.source.byteCount)])
            return try ids.compactMap {
                guard let id = UUID(uuidString: $0), let value = try registeredWithinTransaction(OperationID(id), db: db) else { throw StoreIssue.storageUnavailable }
                return try c2SameSource(value.registration.source, intent.source) ? value.registration : nil
            }
        }
        let same = candidates.filter { $0.copy.sha256 == proposed.sha256 && $0.copy.byteCount == proposed.byteCount }
        if same.isEmpty { return .init(disposition: candidates.isEmpty ? .publishNew : .preserveDifferentContent, physical: .publishNew, validateOriginal: nil) }
        guard Set(same.map(\.recordingID)).count == 1 else { throw StoreIssue.operationConflict }
        var seen = Set<CopyID>(), unusable: (CompleteCopyRegistration, DownloadConfirmedUnusableCopy)?
        var uncertain = false
        for old in same where seen.insert(old.copy.id).inserted {
            do {
                switch try inspectReusableDownloadCopy(old.copy) {
                case .verified(let inspected):
                    let copy = LocalCopy(location: managedCopyLocation(old.copy), byteCount: old.copy.byteCount, contentDigest: old.copy.sha256)
                    return .init(disposition: .reuseVerifiedOriginal(recordingID: old.recordingID, copy: old.copy), physical: .reuseVerifiedOriginal(copy), validateOriginal: { try inspected.validate() })
                case .missing: if unusable == nil { unusable = (old,.missing) }
                case .damaged: if unusable == nil { unusable = (old,.damaged) }
                }
            } catch { uncertain = true }
        }
        guard !uncertain, let (old, reason) = unusable else { throw StoreIssue.storageUnavailable }
        return .init(disposition: .replaceConfirmedUnusable(recordingID: old.recordingID, previousCopyID: old.copy.id, reason: reason), physical: .publishNew, validateOriginal: nil)
    }
}
