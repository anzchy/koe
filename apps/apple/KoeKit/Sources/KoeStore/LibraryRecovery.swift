import Foundation
import Darwin
import GRDB

public enum LibraryCondition: String, Equatable, Codable, Sendable, CaseIterable {
    case ready, upgradeAvailable
    case interruptedWrite, futureVersion, unrecognizedSchema, damaged
    case missing, identityMismatch, inUse, unavailable
}
// Local actions only. None of them connects to a card or deletes a recording.
public enum LibraryRepairStep: String, Equatable, Codable, Sendable, CaseIterable {
    case openLibrary, reopenToFinishRollback, updateApplication, closeOtherWriter
    case reconnectOriginalFolder, checkFolderAccess, keepFolderUnchanged, restoreVerifiedBackup, askForManualRecovery

    // Fixed wording. Callers add nothing from the library or from raw errors.
    public var instruction: String {
        switch self {
        case .openLibrary: "正常打开录音库即可；如需升级，会先自动备份再升级。"
        case .reopenToFinishRollback: "上次写入中途停止。重新打开录音库，未完成的写入会自动撤回。"
        case .updateApplication: "这个录音库由更新版本的应用创建。请更新应用后再打开。"
        case .closeOtherWriter: "录音库正被另一个程序使用。请先退出那个程序，再重试。"
        case .reconnectOriginalFolder: "找不到原来的录音库文件夹，或文件夹已被替换。请放回原文件夹后重试，不要新建同名文件夹。"
        case .checkFolderAccess: "暂时无法读取录音库。请检查文件夹权限和剩余空间后重试。"
        case .keepFolderUnchanged: "请保留整个录音库文件夹，不要移动或删除其中的文件。音频文件没有被改动。"
        case .restoreVerifiedBackup: "可以用已核验的备份恢复数据库。备份之后新增的记录不会自动恢复，对应音频仍保留在文件夹里。"
        case .askForManualRecovery: "没有可用的已核验备份。数据库中的记录可能无法全部读出，请联系支持人员处理。"
        }
    }
}
// Closed whitelist: controlled values and small integers, nothing from the user
// or from an operating-system or SQLite error.
public struct LibraryRecoveryReport: Equatable, Codable, Sendable {
    public let version: Int
    public let condition: LibraryCondition
    public let verifiedBackups: [LibraryBackupReference]
    public let steps: [LibraryRepairStep]
    public var writable: Bool { condition == .ready || condition == .upgradeAvailable }
    init(condition: LibraryCondition, verifiedBackups: [LibraryBackupReference] = []) {
        version = 1; self.condition = condition; self.verifiedBackups = verifiedBackups
        steps = switch condition {
        case .ready, .upgradeAvailable: [.openLibrary]
        case .interruptedWrite: [.reopenToFinishRollback]
        case .futureVersion, .unrecognizedSchema: [.keepFolderUnchanged, .updateApplication]
        case .damaged: [.keepFolderUnchanged, verifiedBackups.isEmpty ? .askForManualRecovery : .restoreVerifiedBackup]
        case .missing, .identityMismatch: [.reconnectOriginalFolder]
        case .inUse: [.closeOtherWriter]
        case .unavailable: [.checkFolderAccess]
        }
    }
}
public struct LibraryRestoreReceipt: Equatable, Codable, Sendable {
    public let restored: LibraryBackupReference
    public let preservedDamagedNumber: Int
}
enum LibraryRestoreStep: Equatable, Sendable { case damagedCopyPreserved, destinationEmptied, databaseReplaced }

public enum LibraryRecovery {
    // Takes the same single-writer lease as open() and then only reads. It never
    // creates a library, finishes a rollback, upgrades or repairs anything.
    public static func inspect(_ root: ManagedLibraryRoot) async -> LibraryRecoveryReport {
        do {
            let (lease, _) = try LibraryRootLease.acquire(.openExisting(root))
            defer { lease.release() }
            let condition = classify(lease)
            let vault = try? LibraryBackupVault.open(statePath: statePath(lease), libraryID: root.libraryID, create: false)
            // Backups this version cannot restore stay on disk but are not offered.
            let usable = try? vault?.verifiedReferences { supported($0, libraryID: root.libraryID) }
            return LibraryRecoveryReport(condition: condition, verifiedBackups: usable ?? [])
        } catch {
            let condition: LibraryCondition = switch error as? StoreIssue {
            case .rootMissing: .missing
            case .rootIdentityMismatch, .linkedObject: .identityMismatch
            case .writerBusy: .inUse
            default: .unavailable
            }
            return LibraryRecoveryReport(condition: condition)
        }
    }
    // Explicit user action for a damaged database only. The damaged bytes are
    // kept, the database file keeps its identity, and audio/ is never touched.
    public static func restore(_ root: ManagedLibraryRoot, backup number: Int) async throws -> LibraryRestoreReceipt {
        try restore(root, backup: number, observe: nil)
    }
    static func restore(_ root: ManagedLibraryRoot, backup number: Int,
                        observe: ((LibraryRestoreStep) throws -> Void)?) throws -> LibraryRestoreReceipt {
        do {
            let (lease, _) = try LibraryRootLease.acquire(.openExisting(root))
            defer { lease.release() }
            guard classify(lease) == .damaged else { throw StoreIssue.operationConflict }
            guard let vault = try LibraryBackupVault.open(statePath: statePath(lease), libraryID: root.libraryID, create: false) else {
                throw StoreIssue.notFound
            }
            return try vault.withVerified(number) { source, digest in
                let snapshot = try LibraryContentSnapshot(source)
                guard supported(source, libraryID: root.libraryID) else { throw StoreIssue.unsupportedVersion }
                let preserved = try preserveDamaged(lease)
                try observe?(.damagedCopyPreserved)
                do { try replace(lease, from: source, digest: digest) }
                catch {
                    // The damaged pages can make a normal SQLite write refuse.
                    // Their bytes are already preserved, so start from empty.
                    guard LibraryIntegrity.isDamage(error) else { throw error }
                    try emptyDatabase(lease)
                    try observe?(.destinationEmptied)
                    try replace(lease, from: source, digest: digest)
                }
                try lease.validate()
                try observe?(.databaseReplaced)
                return LibraryRestoreReceipt(restored: .init(number: number, appliedSequence: snapshot.appliedSequence,
                    recordingCount: snapshot.recordingCount), preservedDamagedNumber: preserved)
            }
        } catch { throw error as? StoreIssue ?? .storageUnavailable }
    }

    private static func statePath(_ lease: LibraryRootLease) -> String { String(lease.databasePath.dropLast("/library.sqlite".count)) }

    private static func classify(_ lease: LibraryRootLease) -> LibraryCondition {
        do {
            // With the lease held no writer is alive, so a sidecar with content
            // is an unfinished write that only a normal open may roll back.
            for name in ["library.sqlite-journal", "library.sqlite-wal"] {
                if try LibraryStateFiles.size(lease.stateFD, name) ?? 0 > 0 { return .interruptedWrite }
            }
            return try LibraryIntegrity.readOnly(lease.databasePath) { try classify($0, libraryID: lease.reference.libraryID) }
        } catch { return LibraryIntegrity.isDamage(error) ? .damaged : .unavailable }
    }
    private static func classify(_ db: Database, libraryID: LibraryID) throws -> LibraryCondition {
        let format = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        if format > 1 { return .futureVersion }
        try LibraryIntegrity.requireIntact(db)
        let core = ["library_header", "logical_recordings", "recording_sources", "local_copies", "registration_operations", "migration_registrations"]
        let tables = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table'"))
        guard format == 1, tables.isSuperset(of: core) else { return .damaged }
        // A header with other columns or value types is unknown, not damaged.
        // Selecting every column keeps a missing one from becoming an SQL error.
        guard try db.columns(in: "library_header").contains(where: { $0.name == "singleton" }) else { return .unrecognizedSchema }
        guard let header = try Row.fetchOne(db, sql: "SELECT * FROM library_header WHERE singleton=1") else { return .damaged }
        guard case .int64(let version)? = try storage(header, "schema_version") else { return .unrecognizedSchema }
        if version > 1 { return .futureVersion }
        guard case .string(let stored)? = try storage(header, "library_id") else { return .unrecognizedSchema }
        guard stored == LibraryDatabase.key(libraryID) else { return .identityMismatch }
        guard version == 1 else { return .damaged }
        let hasLedger = tables.contains("business_migrations")
        if hasLedger {
            // The shared check reads these columns by name and needs them all.
            let columns = Set(try db.columns(in: "business_migrations").map(\.name))
            guard columns.isSuperset(of: ["identifier", "owner", "sequence", "checksum"]) else { return .unrecognizedSchema }
        }
        // The same registration rules open() applies. Newer formats, damage and
        // a foreign library ID are already decided; read errors still propagate.
        do { try LibraryDatabase.validateRecoveryHeader(db, libraryID: libraryID) }
        catch let issue as StoreIssue { return issue == .unsupportedVersion ? .futureVersion : .unrecognizedSchema }
        guard hasLedger else { return .upgradeAvailable }
        // The check above matched every applied row to a feature known to this
        // version and validated its schema. Optional features such as C4 may be
        // installed, but only the shared prefix decides whether to upgrade.
        let applied = Set(try String.fetchAll(db, sql: "SELECT identifier FROM business_migrations"))
        let required = LibraryDatabase.businessMigrations.map(\.registration.identifier)
        return applied.isSuperset(of: required) ? .ready : .upgradeAvailable
    }
    // The stored SQLite type, without the trapping typed Row subscript. Nil
    // means that the column does not exist.
    private static func storage(_ row: Row, _ column: String) throws -> DatabaseValue.Storage? {
        guard row.hasColumn(column) else { return nil }
        return try row.decode(DatabaseValue.self, forColumn: column).storage
    }
    // One rule decides both what a report offers and what restore() accepts.
    private static func supported(_ db: Database, libraryID: LibraryID) -> Bool {
        guard let condition = try? classify(db, libraryID: libraryID) else { return false }
        return condition == .ready || condition == .upgradeAvailable
    }
    // Evidence copy of a file SQLite has already refused. It is not a backup.
    private static func preserveDamaged(_ lease: LibraryRootLease) throws -> Int {
        guard let directory = try LibraryStateFiles.directory(lease.stateFD, "damaged", create: true) else { throw StoreIssue.storageUnavailable }
        defer { Darwin.close(directory) }
        let number = try LibraryStateFiles.nextNumber(statePath(lease) + "/damaged", prefix: "damaged-")
        let name = "damaged-" + String(format: "%06d", number) + ".sqlite"
        let source = try LibraryStateFiles.open(lease.stateFD, "library.sqlite")
        defer { Darwin.close(source) }
        let copy = FileHandle(fileDescriptor: try LibraryStateFiles.create(directory, name), closeOnDealloc: true)
        defer { try? copy.close() }
        do {
            try LibraryStateFiles.read(source) { try copy.write(contentsOf: $0) }
            try copy.synchronize()
            guard try LibraryStateFiles.digest(source) == LibraryStateFiles.digest(copy.fileDescriptor),
                  fsync(directory) == 0 else { throw StoreIssue.storageUnavailable }
        } catch {
            LibraryStateFiles.removeOwned(directory, name, object: copy.fileDescriptor)
            throw error
        }
        return number
    }
    private static func replace(_ lease: LibraryRootLease, from source: Database, digest: String) throws {
        try LibraryBackupVault.copyConsistently(source, to: lease.databasePath)
        try LibraryIntegrity.readOnly(lease.databasePath) { db in
            try LibraryIntegrity.requireIntact(db)
            guard try LibraryContentSnapshot(db).digest == digest else { throw DatabaseError(resultCode: .SQLITE_CORRUPT) }
        }
    }
    // Same inode, zero bytes: SQLite treats it as a new database, while the
    // library's recorded file identity still matches.
    private static func emptyDatabase(_ lease: LibraryRootLease) throws {
        let file = try LibraryStateFiles.open(lease.stateFD, "library.sqlite", writable: true)
        defer { Darwin.close(file) }
        guard ftruncate(file, 0) == 0, fsync(file) == 0 else { throw StoreIssue.storageUnavailable }
    }
}
