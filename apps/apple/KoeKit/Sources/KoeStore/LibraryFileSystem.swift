import Foundation
import Darwin
import CryptoKit
import KoeDownload

// Darwin imports a struct named flock as well as the BSD API. Bind the public
// libSystem symbol with an explicit C ABI, rather than invoking the imported
// type's initializer or relying on an underscored Swift calling-convention shim.
// No symbol or library path is caller-controlled. The image stays retained for
// the call, and lookup failure fails closed before any writer is admitted.
private func libraryFileLock(_ fd: Int32, _ operation: Int32) -> Int32 {
    typealias Function = @convention(c) (Int32, Int32) -> Int32
    guard let image = Darwin.dlopen(nil, RTLD_LAZY | RTLD_LOCAL) else { errno = ENOSYS; return -1 }
    guard let symbol = Darwin.dlsym(image, "flock") else {
        _ = Darwin.dlclose(image); errno = ENOSYS; return -1
    }
    let function = unsafeBitCast(symbol, to: Function.self)
    let result = function(fd, operation)
    let resultErrno = errno
    _ = Darwin.dlclose(image)
    errno = resultErrno // loader cleanup must not erase EWOULDBLOCK/EAGAIN
    return result
}

private struct LibraryObjectID: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    init(_ value: stat) { device = UInt64(truncatingIfNeeded: value.st_dev); inode = UInt64(value.st_ino) }
}
private struct LibraryIdentityFile: Codable, Equatable, Sendable {
    let version: Int
    let libraryID: LibraryID
    let volumeUUID: String? // absent only in the legacy-v1 format
    let root: LibraryObjectID
    let state: LibraryObjectID
    let audio: LibraryObjectID
    let lock: LibraryObjectID
    let database: LibraryObjectID
}

// Private owning capability, never returned to callers. FDs are immutable;
// release/deinit share a mutex, and all other use is serialized by KoeLibrary.
final class LibraryRootLease: @unchecked Sendable {
    let reference: ManagedLibraryRoot
    let databasePath: String
    let rootFD: Int32
    let stateFD: Int32
    let audioFD: Int32
    private let lockFD: Int32
    private let path: String
    private let identity: LibraryIdentityFile
    private let lockID: LibraryObjectID
    private let databaseID: LibraryObjectID
    private let identityTesting: LibraryIdentityTestHooks?
    private let releaseLock = NSLock()
    private var released = false
    private var releaseRequested = false
    private var runtimePins: Set<UUID> = []

    private init(reference: ManagedLibraryRoot, path: String, root: Int32, state: Int32, audio: Int32, lock: Int32,
                 identityTesting: LibraryIdentityTestHooks?) throws {
        self.reference = reference; self.path = path; self.databasePath = path + "/state/library.sqlite"
        self.identityTesting = identityTesting
        rootFD = root; stateFD = state; audioFD = audio; lockFD = lock
        let lockID = try LibraryObjectID(Self.regular(lock, singleLink: true))
        let db = try Self.openFile(state, "library.sqlite", flags: O_RDONLY)
        defer { Darwin.close(db) }
        let databaseID = try LibraryObjectID(Self.regular(db, singleLink: true))
        self.lockID = lockID; self.databaseID = databaseID
        let rootID = try LibraryObjectID(Self.directory(root))
        let stateID = try LibraryObjectID(Self.directory(state)), audioID = try LibraryObjectID(Self.directory(audio))
        guard [stateID, audioID, lockID, databaseID].allSatisfy({ $0.device == rootID.device }) else { throw StoreIssue.rootIdentityMismatch }
        let volumeUUID = try LibraryVolumeIdentity.read(root, provider: identityTesting?.volumeUUID)
        // These object IDs keep CURRENT mount identity for this lease. Durable
        // v2 matching below compares its volume UUID/inodes explicitly instead.
        identity = LibraryIdentityFile(version: 2, libraryID: reference.libraryID, volumeUUID: volumeUUID,
            root: rootID, state: stateID, audio: audioID, lock: lockID, database: databaseID)
    }
    deinit { release() }
    func release() {
        releaseLock.lock(); defer { releaseLock.unlock() }
        releaseRequested = true
        if runtimePins.isEmpty { finishReleaseLocked() }
    }
    // The custody owner, not a caller boolean, keeps this exact acquired OS
    // lease pinned. Neither this UUID nor any descriptor leaves KoeStore.
    func pinTaskRuntime(_ pin: UUID) throws {
        releaseLock.lock(); defer { releaseLock.unlock() }
        try validateLocked(requireIdentity: true)
        guard runtimePins.insert(pin).inserted else { throw StoreIssue.operationConflict }
    }
    func returnTaskRuntimePin(_ pin: UUID) {
        releaseLock.lock(); defer { releaseLock.unlock() }
        guard runtimePins.remove(pin) != nil else { return }
        if releaseRequested && runtimePins.isEmpty { finishReleaseLocked() }
    }
    // releaseLock is held; close/release may be repeated, never unlock twice.
    private func finishReleaseLocked() {
        guard !released else { return }; released = true
        _ = libraryFileLock(lockFD, LOCK_UN)
        for fd in [lockFD, audioFD, stateFD, rootFD] { Darwin.close(fd) }
    }
    static func acquire(_ intent: LibraryOpenIntent, identityTesting: LibraryIdentityTestHooks? = nil) throws -> (LibraryRootLease, Bool) {
        let reference: ManagedLibraryRoot, create: Bool
        switch intent { case .createNew(let root): reference = root; create = true
        case .openExisting(let root): reference = root; create = false }
        let path = try normalizedPath(reference.location)
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { throw StoreIssue.invalidRequest }
        var owned: [Int32] = []
        defer { for fd in owned.reversed() { Darwin.close(fd) } }
        let rootFD: Int32
        if create {
            let parent = try walk(Array(parts.dropLast())); defer { Darwin.close(parent) }
            // Reject missing stable-volume capability before creating anything.
            _ = try LibraryVolumeIdentity.read(parent, provider: identityTesting?.volumeUUID)
            guard mkdirat(parent, name, 0o700) == 0 else {
                if errno == EEXIST { throw StoreIssue.operationConflict }; throw StoreIssue.storageUnavailable
            }
            rootFD = try openDirectory(parent, name)
        } else { rootFD = try walk(parts) }
        owned.append(rootFD)
        if create {
            guard mkdirat(rootFD, "audio", 0o700) == 0, mkdirat(rootFD, "state", 0o700) == 0 else { throw StoreIssue.storageUnavailable }
        }
        let state = try openDirectory(rootFD, "state"); owned.append(state)
        let audio = try openDirectory(rootFD, "audio"); owned.append(audio)
        let lock = try openFile(state, "writer.lock", flags: O_RDWR | (create ? O_CREAT | O_EXCL : 0)); owned.append(lock)
        _ = try regular(lock, singleLink: true)
        guard libraryFileLock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw StoreIssue.writerBusy }; throw StoreIssue.storageUnavailable
        }
        if create {
            let db = try openFile(state, "library.sqlite", flags: O_RDWR | O_CREAT | O_EXCL)
            Darwin.close(db)
        }
        let lease = try LibraryRootLease(reference: reference, path: path, root: rootFD, state: state, audio: audio, lock: lock,
                                         identityTesting: identityTesting)
        owned = [] // lease now owns every FD, including failure cleanup below
        try lease.validate(requireIdentity: !create)
        return (lease, create)
    }
    func publishIdentity() throws {
        try validate(requireIdentity: false)
        let fd = try Self.openFile(stateFD, "library-id.json", flags: O_WRONLY | O_CREAT | O_EXCL)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let info = try Self.regular(fd, singleLink: true)
            guard UInt64(truncatingIfNeeded: info.st_dev) == identity.root.device else { throw StoreIssue.rootIdentityMismatch }
            try file.write(contentsOf: JSONEncoder().encode(identity)); try file.synchronize(); try file.close()
            for dir in [stateFD, audioFD, rootFD] { guard fsync(dir) == 0 else { throw StoreIssue.storageUnavailable } }
        } catch { throw StoreIssue.storageUnavailable }
        try validate()
    }
    // Only KoeLibrary.open calls this, after the real SQLite header/schema
    // constructor has succeeded. Acquire/validate never rewrite legacy metadata.
    func upgradeLegacyIdentityAfterValidatedDatabase() throws {
        try validate()
        let previous = try readIdentity()
        if previous.record.version == 2 { return }
        guard previous.record.version == 1, matchesPersistentIdentity(previous.record) else { throw StoreIssue.rootIdentityMismatch }
        let name = ".identity-v2-" + UUID().uuidString.lowercased()
        let fd = try Self.openFile(stateFD, name, flags: O_WRONLY | O_CREAT | O_EXCL)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var temporaryID: LibraryObjectID?, renamed = false
        defer {
            if !renamed, let temporaryID { removeOwnedIdentityTemporary(name, expected: temporaryID) }
            try? file.close()
        }
        let info = try Self.regular(fd, singleLink: true)
        temporaryID = LibraryObjectID(info)
        guard UInt64(truncatingIfNeeded: info.st_dev) == identity.root.device,
              info.st_mode & 0o777 == 0o600 else { throw StoreIssue.storageUnavailable }
        do {
            try file.write(contentsOf: JSONEncoder().encode(identity)); try file.synchronize()
            try identityTesting?.upgrade?(.temporarySynced)
            try validate()
            let current = try readIdentity()
            guard current.object == previous.object, current.data == previous.data else { throw StoreIssue.rootIdentityMismatch }
            let temporary = try Self.regular(fd, singleLink: true)
            var named = stat()
            guard fstatat(stateFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  LibraryObjectID(temporary) == temporaryID,
                  LibraryObjectID(named) == temporaryID,
                  named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1, named.st_uid == geteuid() else {
                throw StoreIssue.storageUnavailable
            }
            try identityTesting?.upgrade?(.beforeReplacement)
            guard renameat(stateFD, name, stateFD, "library-id.json") == 0 else { throw StoreIssue.storageUnavailable }
            renamed = true
            // Commit point: on a later failure the valid v2 may already be at
            // the identity name. Do not roll it back or claim v1 survived.
            try identityTesting?.upgrade?(.afterReplacement)
            guard fsync(stateFD) == 0 else { throw StoreIssue.storageUnavailable }
            try validate()
        } catch let issue as StoreIssue { throw issue }
        catch { throw StoreIssue.storageUnavailable }
    }
    private struct ReadIdentity {
        let record: LibraryIdentityFile
        let data: Data
        let object: LibraryObjectID
    }
    private func readIdentity() throws -> ReadIdentity {
        let fd = try Self.openFile(stateFD, "library-id.json", flags: O_RDONLY)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let before = try Self.regular(fd, singleLink: true)
        guard before.st_size > 0, before.st_size <= 4096,
              UInt64(truncatingIfNeeded: before.st_dev) == identity.root.device else { throw StoreIssue.rootIdentityMismatch }
        let data: Data
        do { data = try file.readToEnd() ?? Data() } catch { throw StoreIssue.storageUnavailable }
        let after = try Self.regular(fd, singleLink: true)
        var named = stat()
        guard data.count == Int(before.st_size), LibraryObjectID(before) == LibraryObjectID(after), before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              fstatat(stateFD, "library-id.json", &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1, named.st_uid == geteuid(),
              LibraryObjectID(named) == LibraryObjectID(after),
              let record = try? JSONDecoder().decode(LibraryIdentityFile.self, from: data) else { throw StoreIssue.rootIdentityMismatch }
        return ReadIdentity(record: record, data: data, object: LibraryObjectID(after))
    }
    private func matchesPersistentIdentity(_ record: LibraryIdentityFile) -> Bool {
        guard record.libraryID == identity.libraryID else { return false }
        let pairs = [(record.root, identity.root), (record.state, identity.state), (record.audio, identity.audio),
                     (record.lock, identity.lock), (record.database, identity.database)]
        switch record.version {
        case 1:
            // The legacy format has no durable volume proof. It is admissible
            // only while EVERY old current-device/inode proof still matches.
            return record.volumeUUID == nil && pairs.allSatisfy { $0.0 == $0.1 }
        case 2:
            guard let value = record.volumeUUID, let uuid = UUID(uuidString: value),
                  uuid.uuidString.lowercased() == identity.volumeUUID else { return false }
            return pairs.allSatisfy { $0.0.inode == $0.1.inode }
        default: return false
        }
    }
    private func removeOwnedIdentityTemporary(_ name: String, expected: LibraryObjectID) {
        // Only the exact metadata temporary allocated above, never audio or
        // unknown remnants, can be removed on a pre-commit failure.
        var value = stat()
        if fstatat(stateFD, name, &value, AT_SYMLINK_NOFOLLOW) == 0,
           value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1, value.st_uid == geteuid(),
           LibraryObjectID(value) == expected { _ = unlinkat(stateFD, name, 0) }
    }
    func validate(requireIdentity: Bool = true) throws {
        releaseLock.lock(); defer { releaseLock.unlock() }
        try validateLocked(requireIdentity: requireIdentity)
    }
    // Caller already owns releaseLock. Never call the locking wrapper from
    // inside a descriptor scope: NSLock is intentionally nonrecursive.
    private func validateLocked(requireIdentity: Bool) throws {
        guard !released, !releaseRequested else { throw StoreIssue.closed }
        let reopened = try Self.walk(path.split(separator: "/").map(String.init)); defer { Darwin.close(reopened) }
        guard try LibraryObjectID(Self.directory(rootFD)) == identity.root,
              try LibraryObjectID(Self.directory(reopened)) == identity.root else { throw StoreIssue.rootIdentityMismatch }
        for (name, expected, held) in [("state", identity.state, stateFD), ("audio", identity.audio, audioFD)] {
            let fd = try Self.openDirectory(rootFD, name); defer { Darwin.close(fd) }
            guard try LibraryObjectID(Self.directory(held)) == expected,
                  try LibraryObjectID(Self.directory(fd)) == expected else { throw StoreIssue.rootIdentityMismatch }
        }
        guard try LibraryObjectID(Self.regular(lockFD, singleLink: true)) == lockID else { throw StoreIssue.rootIdentityMismatch }
        for (name, expected) in [("writer.lock", lockID), ("library.sqlite", databaseID)] {
            let fd = try Self.openFile(stateFD, name, flags: O_RDONLY); defer { Darwin.close(fd) }
            guard try LibraryObjectID(Self.regular(fd, singleLink: true)) == expected else { throw StoreIssue.rootIdentityMismatch }
        }
        // SQLite sidecars are never allowed to redirect writes outside state/.
        for name in ["library.sqlite-wal", "library.sqlite-shm", "library.sqlite-journal"] {
            var value = stat()
            if fstatat(stateFD, name, &value, AT_SYMLINK_NOFOLLOW) == 0 {
                guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1, value.st_uid == geteuid(),
                      UInt64(truncatingIfNeeded: value.st_dev) == identity.root.device else { throw StoreIssue.linkedObject }
            } else if errno != ENOENT { throw StoreIssue.storageUnavailable }
        }
        if requireIdentity {
            guard try matchesPersistentIdentity(readIdentity().record) else { throw StoreIssue.rootIdentityMismatch }
        }
    }
    // File-private, nonescaping and synchronous. Callers borrow the directory
    // FD only in this scope, returning owned inspectors/stat values, not the FD.
    fileprivate func withValidatedAudioFD<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        releaseLock.lock(); defer { releaseLock.unlock() }
        try validateLocked(requireIdentity: true)
        return try body(audioFD)
    }
    // Inert unless this instance has a test observer. This is an actual mutex
    // availability measurement, not an authorization flag or an FD export.
    func observeInspectionBoundary() throws {
        guard let observe = identityTesting?.inspection else { return }
        let available = releaseLock.try()
        if available { releaseLock.unlock() }
        try observe(available) // a throwing RED observer aborts before audioFD use
    }
    func inspect(_ copy: LibraryCopy, cooperateWithCancellation: Bool = false) throws -> LibraryInspectedFile {
        let inspected = try withValidatedAudioFD { audioFD in
            let parts = copy.relativePath.value.split(separator: "/").map(String.init)
            guard parts.count == 2, parts[0] == "audio" else { throw StoreIssue.unsafeRelativePath }
            let fd: Int32
            do { fd = try Self.openFile(audioFD, parts[1], flags: O_RDONLY) }
            catch StoreIssue.rootMissing { throw StoreIssue.invalidCompleteFile }
            var before = stat()
            guard fstat(fd, &before) == 0 else { Darwin.close(fd); throw StoreIssue.storageUnavailable }
            guard UInt64(truncatingIfNeeded: before.st_dev) == identity.audio.device else { Darwin.close(fd); throw StoreIssue.invalidCompleteFile }
            return LibraryInspectedFile(root: self, fd: fd, name: parts[1], before: before)
        }
        try inspected.verifyContent(copy, cooperateWithCancellation: cooperateWithCancellation)
        return inspected
    }
    // C2 alone may inspect the two names of a receipt-proven publication.
    // Ordinary C1 inspection stays single-link and never follows aliases.
    func inspectDownloadReceipt(_ receipt: DownloadPublicationReceipt, published: Bool,
                                requireUnpublished: Bool, cooperateWithCancellation: Bool = false) throws -> LibraryInspectedFile {
        let result = try withValidatedAudioFD { audioFD in
            guard receipt.intent.libraryID == reference.libraryID else { throw StoreIssue.rootIdentityMismatch }
            let part = receipt.part.value.split(separator: "/").map(String.init)
            let destination = receipt.proposedCopy.relativePath.value.split(separator: "/").map(String.init)
            guard part.count == 2, destination.count == 2, part[0] == "audio", destination[0] == "audio",
                  part[1].hasPrefix(".partial-"), !destination[1].hasPrefix("."), destination[1].hasSuffix(".ogg"),
                  part[1] != destination[1] else { throw StoreIssue.unsafeRelativePath }
            let name = published ? destination[1] : part[1], other = published ? part[1] : destination[1]
            let fd = try Self.openFile(audioFD, name, flags: O_RDONLY)
            var value = stat()
            guard fstat(fd, &value) == 0 else { Darwin.close(fd); throw StoreIssue.storageUnavailable }
            var names = [name], alias = stat()
            let found = fstatat(audioFD, other, &alias, AT_SYMLINK_NOFOLLOW)
            if found == 0 {
                guard !requireUnpublished else { Darwin.close(fd); throw StoreIssue.operationConflict }
                guard alias.st_mode & S_IFMT == S_IFREG, alias.st_uid == geteuid(),
                      alias.st_dev == value.st_dev, alias.st_ino == value.st_ino else {
                    Darwin.close(fd); throw StoreIssue.linkedObject
                }
                names.append(other)
            } else if errno != ENOENT { Darwin.close(fd); throw StoreIssue.storageUnavailable }
            var audio = stat()
            guard fstat(audioFD, &audio) == 0,
                  audio.st_dev == value.st_dev, UInt64(truncatingIfNeeded: audio.st_dev) == identity.audio.device,
                  UInt64(value.st_ino) == receipt.partObject.inode,
                  UInt64(value.st_nlink) == UInt64(names.count) else { Darwin.close(fd); throw StoreIssue.invalidCompleteFile }
            if published && !requireUnpublished {
                // Only the already-durable published recovery path may disregard
                // historical mount numbering, and only after a real v2 anchor.
                do {
                    let record = try readIdentity().record
                    guard record.version == 2, matchesPersistentIdentity(record) else { throw StoreIssue.rootIdentityMismatch }
                } catch { Darwin.close(fd); throw error }
            } else if UInt64(truncatingIfNeeded: value.st_dev) != receipt.partObject.device {
                Darwin.close(fd); throw StoreIssue.invalidCompleteFile
            }
            return LibraryInspectedFile(root: self, fd: fd, name: name, before: value, boundNames: names)
        }
        try result.verifyContent(receipt.proposedCopy, cooperateWithCancellation: cooperateWithCancellation)
        return result
    }
    func inspectExistingDownloadCopy(_ copy: LibraryCopy, cooperateWithCancellation: Bool = false) throws -> LibraryCopyInspection {
        let before = try withValidatedAudioFD { audioFD -> stat? in
            let parts = copy.relativePath.value.split(separator: "/").map(String.init)
            guard parts.count == 2, parts[0] == "audio" else { throw StoreIssue.unsafeRelativePath }
            var value = stat()
            if fstatat(audioFD, parts[1], &value, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw StoreIssue.storageUnavailable
            }
            guard value.st_mode & S_IFMT == S_IFREG, value.st_uid == geteuid(), value.st_nlink == 1 else { throw StoreIssue.linkedObject }
            return value
        }
        guard let before else { return .missing }
        do { return .verified(try inspect(copy, cooperateWithCancellation: cooperateWithCancellation)) }
        catch StoreIssue.invalidCompleteFile {
            try withValidatedAudioFD { audioFD in
                let name = copy.relativePath.value.split(separator: "/")[1]
                var after = stat()
                guard fstatat(audioFD, String(name), &after, AT_SYMLINK_NOFOLLOW) == 0,
                      before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
                      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                      before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
                    throw StoreIssue.storageUnavailable // drifting attributes are not proof of corruption
                }
            }
            return .damaged
        }
    }
    // Metadata only: never opens a recording or follows a link. Anything other
    // than a plain absence or the registered kind and size needs a review. A second
    // name is accepted only if it is the temporary name in this copy's receipt.
    func audioFileStates(_ copies: [LibraryCopy], receipts: [CopyID: DownloadPublicationReceipt] = [:]) throws
        -> [(state: RecordingFileState, hasSecondName: Bool)] {
        try withValidatedAudioFD { audioFD in
            copies.map { copy -> (state: RecordingFileState, hasSecondName: Bool) in
                let parts = copy.relativePath.value.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0] == "audio" else { return (.pendingReview, false) }
                // Look at the temporary name first: if it is removed right after, the
                // registered file is seen with a single name again.
                let temporary = receipts[copy.id].flatMap { publishedTemporary($0, of: copy, in: audioFD) }
                var value = stat()
                guard fstatat(audioFD, String(parts[1]), &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return (errno == ENOENT ? .missing : .pendingReview, false)
                }
                guard value.st_mode & S_IFMT == S_IFREG, value.st_uid == geteuid(),
                      UInt64(truncatingIfNeeded: value.st_dev) == identity.audio.device,
                      value.st_size >= 0, UInt64(value.st_size) == copy.byteCount else { return (.pendingReview, false) }
                if value.st_nlink == 1 { return (.present, false) }
                let explained = value.st_nlink == 2 && temporary == LibraryObjectID(value)
                return (explained ? .present : .pendingReview, value.st_nlink == 2)
            }
        }
    }
    private func publishedTemporary(_ receipt: DownloadPublicationReceipt, of copy: LibraryCopy, in audioFD: Int32) -> LibraryObjectID? {
        let part = receipt.part.value.split(separator: "/", omittingEmptySubsequences: false)
        guard receipt.proposedCopy == copy, part.count == 2, part[0] == "audio", part[1].hasPrefix(".partial-") else { return nil }
        var value = stat()
        guard fstatat(audioFD, String(part[1]), &value, AT_SYMLINK_NOFOLLOW) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_uid == geteuid(), UInt64(value.st_ino) == receipt.partObject.inode else { return nil }
        return LibraryObjectID(value)
    }
    private static func normalizedPath(_ url: URL) throws -> String {
        guard url.isFileURL, url.query == nil, url.fragment == nil,
              url.host == nil || url.host == "" || url.host == "localhost" else { throw StoreIssue.invalidRequest }
        var path = url.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }), path != "/" else { throw StoreIssue.invalidRequest }
        // Only fixed OS aliases are normalized. Never resolve arbitrary caller
        // symlinks (notably a replaced library root or its audio directory).
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        return path
    }
    private static func walk(_ parts: [String]) throws -> Int32 {
        var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw StoreIssue.storageUnavailable }
        do {
            for part in parts {
                let next = try openDirectory(current, part); Darwin.close(current); current = next
            }
            return current
        } catch { Darwin.close(current); throw error }
    }
    private static func openDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure(parent, name) }
        return fd
    }
    private static func openFile(_ parent: Int32, _ name: String, flags: Int32) throws -> Int32 {
        let fd = openat(parent, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure(parent, name) }
        return fd
    }
    private static func failure(_ parent: Int32, _ name: String) -> StoreIssue {
        let code = errno
        var value = stat()
        if fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0, value.st_mode & S_IFMT == S_IFLNK { return .linkedObject }
        return code == ENOENT ? .rootMissing : .storageUnavailable
    }
    private static func directory(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw StoreIssue.storageUnavailable }
        return info
    }
    private static func regular(_ fd: Int32, singleLink: Bool) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { throw StoreIssue.linkedObject }
        guard !singleLink || info.st_nlink == 1 else { throw StoreIssue.linkedObject }
        return info
    }
}

// Immutable validated FD retained through the synchronous DB transaction. No
// file mutation is exported; destruction occurs after the DB closure joins.
final class LibraryInspectedFile: @unchecked Sendable {
    private let root: LibraryRootLease
    private let fd: Int32
    private let name: String
    private let before: stat
    private let boundNames: [String]
    init(root: LibraryRootLease, fd: Int32, name: String, before: stat, boundNames: [String]? = nil) {
        self.root = root; self.fd = fd; self.name = name; self.before = before
        self.boundNames = boundNames ?? [name]
    }
    func verifyContent(_ copy: LibraryCopy, cooperateWithCancellation: Bool = false) throws {
        if cooperateWithCancellation { try Task.checkCancellation() }
        let info = before
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), UInt64(info.st_nlink) == UInt64(boundNames.count),
              info.st_size > 0, info.st_size <= 128 * 1024 * 1024, UInt64(info.st_size) == copy.byteCount else { throw StoreIssue.invalidCompleteFile }
        var bytes = Data(), hash = SHA256(), chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            if cooperateWithCancellation { try Task.checkCancellation() }
            let count = chunk.withUnsafeMutableBufferPointer { buffer in
                Darwin.read(fd, buffer.baseAddress, buffer.count)
            }
            if count < 0 { if errno == EINTR { continue }; throw StoreIssue.storageUnavailable }
            if count == 0 { break }
            guard bytes.count + count <= 128 * 1024 * 1024 else { throw StoreIssue.invalidCompleteFile }
            let data = Data(chunk.prefix(count)); bytes.append(data); hash.update(data: data)
        }
        if cooperateWithCancellation { try Task.checkCancellation() }
        do { try DownloadOgg.validate(bytes) } catch { throw StoreIssue.invalidCompleteFile }
        if cooperateWithCancellation { try Task.checkCancellation() }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard bytes.count == Int(info.st_size), digest == copy.sha256 else { throw StoreIssue.invalidCompleteFile }
        try validate()
    }
    deinit { Darwin.close(fd) }
    func validate() throws {
        try root.withValidatedAudioFD { audioFD in
            try root.observeInspectionBoundary()
            var after = stat(), named = stat()
            guard fstat(fd, &after) == 0, fstatat(audioFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  named.st_mode & S_IFMT == S_IFREG, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
                  after.st_dev == named.st_dev, after.st_ino == named.st_ino,
                  before.st_size == after.st_size,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw StoreIssue.invalidCompleteFile }
            guard UInt64(after.st_nlink) == UInt64(boundNames.count), after.st_uid == geteuid() else { throw StoreIssue.invalidCompleteFile }
            for alias in boundNames {
                var object = stat()
                guard fstatat(audioFD, alias, &object, AT_SYMLINK_NOFOLLOW) == 0,
                      object.st_mode & S_IFMT == S_IFREG, object.st_uid == geteuid(),
                      object.st_dev == after.st_dev, object.st_ino == after.st_ino else { throw StoreIssue.invalidCompleteFile }
            }
        }
    }
}

// Only fresh strict inspection, never stale metadata flags, yields verified.
enum LibraryCopyInspection: Sendable {
    case missing, damaged, verified(LibraryInspectedFile)
}
