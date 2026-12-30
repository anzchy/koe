import Foundation
import Darwin
import CryptoKit
import GRDB

// Whitelisted summary of one verified backup. It carries no location, digest,
// serial, file name, title or timestamp.
public struct LibraryBackupReference: Equatable, Codable, Sendable {
    public let number: Int
    public let appliedSequence: UInt32
    public let recordingCount: Int
    public init(number: Int, appliedSequence: UInt32, recordingCount: Int) {
        self.number = number; self.appliedSequence = appliedSequence; self.recordingCount = recordingCount
    }
}

// Logical database content read through one SQLite connection. Equality of two
// digests means the same schema text and the same rows, not the same file.
struct LibraryContentSnapshot: Equatable, Sendable {
    let digest: String
    let appliedSequence: UInt32
    let recordingCount: Int

    init(_ db: Database) throws {
        var hash = LibraryValueHash()
        for row in try Row.fetchAll(db, sql: "SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name") { hash.add(row) }
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type='table' AND (name NOT LIKE 'sqlite_%' OR name='sqlite_sequence') ORDER BY name
            """)
        for table in tables {
            hash.add(table)
            let rows = try Row.fetchCursor(db, sql: "SELECT * FROM \(table.quotedDatabaseIdentifier)")
            while let row = try rows.next() { hash.add(row) }
        }
        digest = hash.finish()
        appliedSequence = tables.contains("business_migrations")
            ? UInt32(clamping: try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM business_migrations") ?? 0) : 1
        recordingCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM logical_recordings") ?? 0
    }
}

// Length/type-prefixed values keep adjacent columns from aliasing each other.
struct LibraryValueHash {
    private var hash = SHA256()
    mutating func add(_ row: Row) {
        frame(82, Data(String(row.count).utf8))
        for value in row.databaseValues {
            switch value.storage {
            case .null: frame(0, Data())
            case .int64(let number): frame(1, Data(String(number).utf8))
            case .double(let number): frame(2, Data(String(number.bitPattern).utf8))
            case .string(let text): frame(3, Data(text.utf8))
            case .blob(let bytes): frame(4, bytes)
            }
        }
    }
    mutating func add(_ text: String) { frame(84, Data(text.utf8)) }
    private mutating func frame(_ tag: UInt8, _ bytes: Data) {
        hash.update(data: Data([tag]) + Data("\(bytes.count):".utf8)); hash.update(data: bytes)
    }
    func finish() -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
}

enum LibraryIntegrity {
    // Reads every page, index and constraint. A database that fails this must
    // not be written again, even where some of its rows are still readable.
    static func requireIntact(_ db: Database) throws {
        guard try String.fetchAll(db, sql: "PRAGMA integrity_check(1)") == ["ok"],
              try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil else {
            throw DatabaseError(resultCode: .SQLITE_CORRUPT)
        }
    }
    static func isDamage(_ error: any Error) -> Bool {
        guard let code = (error as? DatabaseError)?.resultCode.primaryResultCode else { return false }
        return code == .SQLITE_CORRUPT || code == .SQLITE_NOTADB
    }
    static func readOnly<Value>(_ path: String, _ body: (Database) throws -> Value) throws -> Value {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        defer { try? queue.close() }
        return try queue.read(body)
    }
}

enum LibraryBackupStep: Equatable, Sendable { case copied, verified }

// One directory inside state/, only used while the caller holds the library's
// writer lease. Retention policy: every distinct backup is kept, an unchanged
// database reuses its verified backup, and nothing here deletes a published one.
final class LibraryBackupVault {
    private struct Manifest: Codable {
        let version: Int
        let number: Int
        let libraryID: LibraryID
        let appliedSequence: UInt32
        let recordingCount: Int
        let byteCount: UInt64
        let fileSHA256: String
        let contentSHA256: String
        var reference: LibraryBackupReference {
            .init(number: number, appliedSequence: appliedSequence, recordingCount: recordingCount)
        }
    }
    private let path: String
    private let fd: Int32
    private let libraryID: LibraryID

    // Returns nil only when the vault does not exist and creation is not asked.
    static func open(statePath: String, libraryID: LibraryID, create: Bool) throws -> LibraryBackupVault? {
        let state = Darwin.open(statePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard state >= 0 else { throw StoreIssue.storageUnavailable }
        defer { Darwin.close(state) }
        guard let fd = try LibraryStateFiles.directory(state, "backups", create: create) else { return nil }
        return LibraryBackupVault(path: statePath + "/backups", fd: fd, libraryID: libraryID)
    }
    private init(path: String, fd: Int32, libraryID: LibraryID) { self.path = path; self.fd = fd; self.libraryID = libraryID }
    deinit { Darwin.close(fd) }

    static func name(_ number: Int, _ suffix: String) -> String { "backup-" + String(format: "%06d", number) + suffix }

    // SQLite's own online backup API reads one consistent snapshot, including
    // committed pages that a copy of the main file alone would miss.
    static func copyConsistently(_ source: Database, to destination: String) throws {
        let queue = try DatabaseQueue(path: destination)
        do {
            try queue.writeWithoutTransaction { target in
                try target.execute(sql: "PRAGMA synchronous = FULL")
                try source.backup(to: target)
            }
            try queue.close()
        } catch { try? queue.close(); throw error }
    }

    // `db` must be inside a read transaction, so the snapshot and the copy are
    // taken from the same committed state.
    func capture(_ db: Database, observe: ((LibraryBackupStep) throws -> Void)? = nil) throws -> LibraryBackupReference {
        let snapshot = try LibraryContentSnapshot(db)
        for manifest in try manifests() where manifest.contentSHA256 == snapshot.digest {
            if (try? verify(manifest)) != nil { return manifest.reference }
        }
        let number = try LibraryStateFiles.nextNumber(path, prefix: "backup-")
        let file = Self.name(number, ".sqlite")
        let backup = try LibraryStateFiles.create(fd, file)
        defer { Darwin.close(backup) }
        do {
            try Self.copyConsistently(db, to: path + "/" + file)
            try LibraryStateFiles.requireSame(backup, fd, file)
            guard fsync(backup) == 0 else { throw StoreIssue.storageUnavailable }
            try observe?(.copied)
            let (digest, count) = try LibraryStateFiles.digest(backup)
            let manifest = Manifest(version: 1, number: number, libraryID: libraryID, appliedSequence: snapshot.appliedSequence,
                recordingCount: snapshot.recordingCount, byteCount: count, fileSHA256: digest, contentSHA256: snapshot.digest)
            try verify(manifest)
            // The manifest is written last. Without it the copy is not a backup.
            let record = try LibraryStateFiles.create(fd, Self.name(number, ".json"))
            let handle = FileHandle(fileDescriptor: record, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: JSONEncoder().encode(manifest)); try handle.synchronize()
            guard fsync(fd) == 0 else { throw StoreIssue.storageUnavailable }
            try observe?(.verified)
            return manifest.reference
        } catch {
            // An unpublished copy made by this call is no one's only asset. A
            // published pair stays, whatever failed afterwards.
            if !published(number) {
                LibraryStateFiles.removeOwned(fd, file, object: backup)
                _ = unlinkat(fd, file + "-journal", 0)
                _ = unlinkat(fd, Self.name(number, ".json"), 0)
            }
            throw error
        }
    }
    private func published(_ number: Int) -> Bool { manifest(number) != nil }

    func verifiedReferences(where accepts: (Database) -> Bool) throws -> [LibraryBackupReference] {
        try manifests().compactMap { manifest in
            (try? withVerified(manifest.number) { db, _ in accepts(db) }) == true ? manifest.reference : nil
        }
    }
    // Newest first.
    private func manifests() throws -> [Manifest] {
        try LibraryStateFiles.numbers(path, prefix: "backup-", suffix: ".json").sorted(by: >).compactMap { manifest($0) }
    }
    private func manifest(_ number: Int) -> Manifest? {
        guard let file = try? LibraryStateFiles.open(fd, Self.name(number, ".json")) else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097), data.count <= 4096,
              let value = try? JSONDecoder().decode(Manifest.self, from: data),
              value.version == 1, value.number == number, value.libraryID == libraryID else { return nil }
        return value
    }
    private func verify(_ manifest: Manifest) throws {
        let name = Self.name(manifest.number, ".sqlite")
        let file = try LibraryStateFiles.open(fd, name)
        defer { Darwin.close(file) }
        let (digest, count) = try LibraryStateFiles.digest(file)
        guard digest == manifest.fileSHA256, count == manifest.byteCount else { throw StoreIssue.storageUnavailable }
        try LibraryIntegrity.readOnly(path + "/" + name) { db in
            try LibraryIntegrity.requireIntact(db)
            let snapshot = try LibraryContentSnapshot(db)
            guard snapshot.digest == manifest.contentSHA256, snapshot.appliedSequence == manifest.appliedSequence,
                  snapshot.recordingCount == manifest.recordingCount,
                  try String.fetchOne(db, sql: "SELECT library_id FROM library_header WHERE singleton=1") == LibraryDatabase.key(libraryID) else {
                throw StoreIssue.storageUnavailable
            }
        }
        try LibraryStateFiles.requireSame(file, fd, name)
    }
    // Opens the exact verified backup. The content digest lets a restore prove
    // that the live database now holds the same rows.
    func withVerified<Value>(_ number: Int, _ body: (Database, _ contentDigest: String) throws -> Value) throws -> Value {
        guard let manifest = manifest(number) else { throw StoreIssue.notFound }
        try verify(manifest)
        return try LibraryIntegrity.readOnly(path + "/" + Self.name(number, ".sqlite")) { try body($0, manifest.contentSHA256) }
    }
}

// Descriptor-relative helpers for the recovery-owned directories in state/.
enum LibraryStateFiles {
    static func directory(_ parent: Int32, _ name: String, create: Bool) throws -> Int32? {
        if create, mkdirat(parent, name, 0o700) == 0 {
            guard fsync(parent) == 0 else { throw StoreIssue.storageUnavailable }
        } else if create, errno != EEXIST { throw StoreIssue.storageUnavailable }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT, !create { return nil }
            var value = stat()
            let linked = fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 && value.st_mode & S_IFMT == S_IFLNK
            throw linked ? StoreIssue.linkedObject : StoreIssue.storageUnavailable
        }
        var info = stat(), owner = stat()
        guard fstat(fd, &info) == 0, fstat(parent, &owner) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, info.st_dev == owner.st_dev else { Darwin.close(fd); throw StoreIssue.storageUnavailable }
        return fd
    }
    static func create(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreIssue.storageUnavailable }
        return fd
    }
    static func open(_ parent: Int32, _ name: String, writable: Bool = false) throws -> Int32 {
        let fd = openat(parent, name, (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ELOOP ? StoreIssue.linkedObject : StoreIssue.storageUnavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else {
            Darwin.close(fd); throw StoreIssue.linkedObject
        }
        return fd
    }
    static func requireSame(_ file: Int32, _ parent: Int32, _ name: String) throws {
        var held = stat(), named = stat()
        guard fstat(file, &held) == 0, fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_dev == named.st_dev, held.st_ino == named.st_ino, named.st_nlink == 1 else { throw StoreIssue.linkedObject }
    }
    static func removeOwned(_ parent: Int32, _ name: String, object: Int32) {
        if (try? requireSame(object, parent, name)) != nil { _ = unlinkat(parent, name, 0) }
    }
    static func size(_ parent: Int32, _ name: String) throws -> Int64? {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info.st_size }
        guard errno == ENOENT else { throw StoreIssue.storageUnavailable }
        return nil
    }
    // Any leftover counts, so an interrupted attempt's number is never reused.
    static func nextNumber(_ path: String, prefix: String) throws -> Int {
        (try numbers(path, prefix: prefix, suffix: nil).max() ?? 0) + 1
    }
    static func numbers(_ path: String, prefix: String, suffix: String?) throws -> [Int] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: path) } catch { throw StoreIssue.storageUnavailable }
        return names.compactMap { name in
            guard name.hasPrefix(prefix), suffix.map({ name.hasSuffix($0) }) ?? true,
                  let dot = name.firstIndex(of: ".") else { return nil }
            return Int(name[name.index(name.startIndex, offsetBy: prefix.count)..<dot])
        }
    }
    static func digest(_ fd: Int32) throws -> (sha256: String, count: UInt64) {
        var hash = SHA256(), count: UInt64 = 0
        try read(fd) { hash.update(data: $0); count += UInt64($0.count) }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), count)
    }
    static func read(_ fd: Int32, _ body: (Data) throws -> Void) throws {
        var chunk = [UInt8](repeating: 0, count: 65_536), offset: off_t = 0
        while true {
            let count = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
            if count < 0 { if errno == EINTR { continue }; throw StoreIssue.storageUnavailable }
            if count == 0 { return }
            try body(Data(chunk.prefix(count))); offset += off_t(count)
        }
    }
}
