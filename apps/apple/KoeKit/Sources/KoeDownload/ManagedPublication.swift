import Foundation
import Darwin
import CryptoKit

public enum ManagedPublicationBoundary: String, Codable, Sendable {
    case intentBefore, intentAfter, receiptBefore, receiptAfter, beforePublication
    case linkedBeforeUnlink, directorySynced, reuseBeforeDiscard, beforeTemporaryUnlink
    case transactionBeforeCommit, transactionCommitted, beforeCompletion, completionAfter
}
public typealias ManagedPublicationObserver = @Sendable (ManagedPublicationBoundary, UUID) -> Void
public struct ManagedDownloadContext: Sendable {
    public let itemID: UUID
    public let attemptID: UUID
    public let request: DownloadRequest
    public let directory: URL
    init(itemID: UUID, attemptID: UUID, request: DownloadRequest, directory: URL) {
        self.itemID = itemID; self.attemptID = attemptID; self.request = request; self.directory = directory
    }
}
public struct ManagedDownloadPermit: Sendable {
    public let id: UUID
    public let operationID: UUID
    public let itemID: UUID
    public let attemptID: UUID
    public let directory: ManagedPublicationDirectory
    private let observer: ManagedPublicationObserver?
    public init(id: UUID = UUID(), operationID: UUID, context: ManagedDownloadContext,
                directory: ManagedPublicationDirectory, observer: ManagedPublicationObserver? = nil) {
        self.id = id; self.operationID = operationID; self.itemID = context.itemID
        self.attemptID = context.attemptID; self.directory = directory; self.observer = observer
    }
    public func observe(_ boundary: ManagedPublicationBoundary) { observer?(boundary, operationID) }
}
public enum ManagedPublicationDisposition: Sendable {
    case publishNew
    case reuseVerifiedOriginal(LocalCopy)
}
public struct ManagedPublicationPlan: Sendable {
    public let permitID: UUID
    public let operationID: UUID
    public let attemptID: UUID
    public let materialID: UUID
    public let disposition: ManagedPublicationDisposition
    public let validateOriginal: (@Sendable () throws -> Void)?
    public init(permit: ManagedDownloadPermit, material: DownloadPreparedPublication,
                disposition: ManagedPublicationDisposition, validateOriginal: (@Sendable () throws -> Void)? = nil) {
        permitID = permit.id; operationID = permit.operationID; attemptID = permit.attemptID
        materialID = material.identifier; self.disposition = disposition; self.validateOriginal = validateOriginal
    }
}
public enum ManagedRegistrationState: String, Codable, Equatable, Sendable {
    case registered, savedPendingRegistration, pendingReview, unknown
}
public struct ManagedRegistrationAcknowledgement: Equatable, Codable, Sendable {
    public let operationID: UUID
    public let attemptID: UUID
    public let state: ManagedRegistrationState
    public let recordingID: UUID?
    public let copyID: UUID?
    public let requiresReview: Bool
    public init(operationID: UUID, attemptID: UUID, state: ManagedRegistrationState, recordingID: UUID? = nil, copyID: UUID? = nil, requiresReview: Bool = false) {
        self.operationID = operationID; self.attemptID = attemptID; self.state = state
        self.recordingID = recordingID; self.copyID = copyID; self.requiresReview = requiresReview
    }
    public var permitsContinuation: Bool { state == .registered && recordingID != nil && copyID != nil && !requiresReview }
}
public protocol ManagedDownloadPolicy: Sendable {
    func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit
    func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws
    func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan
    func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws
    func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement
    func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement
}
public struct ManagedPhysicalPublication: Sendable {
    public let copy: LocalCopy
    public let directorySynced: Bool
    init(copy: LocalCopy, directorySynced: Bool) { self.copy = copy; self.directorySynced = directorySynced }
}
public enum ManagedPublicationWriteFailure: Error, Sendable { case physicalSaved(ManagedPhysicalPublication) }

// Internal test seam for the capacity check. Nil, the default, uses the volume's
// own figure; a value can only lower that figure, never admit a download.
enum ManagedCapacityTesting { @TaskLocal static var availableBytes: UInt64? }

// Independent immutable parent FD; identity validation supplied by Store never
// exports its lease/queue/FD. All mutations use *at on THIS descriptor, not URLs.
public final class ManagedPublicationDirectory: @unchecked Sendable {
    public let root: URL
    private let handle: FileHandle
    private var fd: Int32 { handle.fileDescriptor }
    private let device: dev_t
    private let inode: ino_t
    private let validateIdentity: @Sendable () throws -> Void
    private let testingFsyncResult: (@Sendable () -> Int32?)?
    public convenience init(existing root: URL, validateIdentity: @escaping @Sendable () throws -> Void) throws {
        try self.init(existing: root, validateIdentity: validateIdentity, testingFsyncResult: nil)
    }
    // Internal fixture constructor only. Nil always executes the real syscall;
    // the optional result may inject failure, never successful durability.
    init(existing root: URL, validateIdentity: @escaping @Sendable () throws -> Void,
         testingFsyncResult: (@Sendable () -> Int32?)?) throws {
        guard root.isFileURL else { throw DownloadIssue.storageFailure }
        let normalized = root.standardizedFileURL
        self.root = normalized; self.validateIdentity = validateIdentity; self.testingFsyncResult = testingFsyncResult
        try validateIdentity()
        let opened = try Self.walk(normalized.path)
        var info = stat()
        guard fstat(opened, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { Darwin.close(opened); throw DownloadIssue.storageFailure }
        handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true); device = info.st_dev; inode = info.st_ino
        try validateNow()
    }
    deinit { try? handle.close() }
    public func validateNow() throws {
        try validateIdentity()
        let current = try Self.walk(root.path); defer { Darwin.close(current) }
        var info = stat(), owned = stat()
        guard fstat(current, &info) == 0, fstat(fd, &owned) == 0, info.st_dev == device, info.st_ino == inode,
              owned.st_dev == device, owned.st_ino == inode, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_mode & 0o300 == 0o300, faccessat(fd, ".", W_OK | X_OK, 0) == 0 else { throw DownloadIssue.storageFailure }
    }
    public func validateCapacity(for bytes: UInt64) throws {
        try validateNow()
        var info = statfs()
        guard fstatfs(fd, &info) == 0, let blocks = UInt64(exactly: info.f_bavail), let size = UInt64(exactly: info.f_bsize) else { throw DownloadIssue.storageFailure }
        let (actual, overflow) = blocks.multipliedReportingOverflow(by: size)
        let available = min(actual, ManagedCapacityTesting.availableBytes ?? actual)
        // Conservative reserve for library state writes, not a guarantee of actual capacity.
        let (required, requiredOverflow) = bytes.addingReportingOverflow(DownloadStorageAllowance.stateWriteBytes)
        guard !overflow, !requiredOverflow, available >= required else { throw DownloadIssue.storageFailure }
    }
    public func matches(_ url: URL) -> Bool {
        guard url.isFileURL, url.query == nil, url.fragment == nil, url.host == nil || url.host == "" || url.host == "localhost" else { return false }
        return Self.path(url.standardizedFileURL.path) == Self.path(root.standardizedFileURL.path)
    }
    private static func path(_ value: String) -> String {
        if value.hasPrefix("/var/") || value.hasPrefix("/tmp/") { return "/private" + value }
        return value
    }
    private static func walk(_ raw: String) throws -> Int32 {
        let raw = path(raw), parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard raw.hasPrefix("/"), parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw DownloadIssue.storageFailure }
        var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw DownloadIssue.storageFailure }
        for part in parts.dropFirst() {
            let next = openat(current, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(current)
            guard next >= 0 else { throw DownloadIssue.storageFailure }
            current = next
        }
        return current
    }
    private func leaf(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { throw DownloadIssue.storageFailure }
    }
    func create(_ name: String) throws -> Int32 {
        try leaf(name); try validateNow()
        let result = openat(fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard result >= 0 else { throw DownloadIssue.storageFailure }; return result
    }
    func object(_ name: String) throws -> stat {
        try leaf(name); var result = stat()
        guard fstatat(fd, name, &result, AT_SYMLINK_NOFOLLOW) == 0, result.st_mode & S_IFMT == S_IFREG,
              result.st_uid == geteuid() else { throw DownloadIssue.storageFailure }
        return result
    }
    func inspect(_ name: String) throws -> LocalCopy {
        try leaf(name); try validateNow()
        let opened = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { throw DownloadIssue.storageFailure }
        return try downloadInspectFile(fd: opened, location: root.appendingPathComponent(name)) { try self.object(name) }
    }
    func link(_ part: String, _ destination: String) throws {
        try leaf(part); try leaf(destination); try validateNow()
        guard linkat(fd, part, fd, destination, 0) == 0 else { throw DownloadIssue.storageFailure }
    }
    func unlinkOwned(_ part: String, expectedDevice: UInt64, inode: UInt64) throws {
        try validateNow(); let info = try object(part)
        guard UInt64(truncatingIfNeeded: info.st_dev) == expectedDevice, UInt64(info.st_ino) == inode else { throw DownloadIssue.storageFailure }
        guard unlinkat(fd, part, 0) == 0 else { throw DownloadIssue.storageFailure }
    }
    func synchronize() throws {
        try validateNow()
        let code: Int32
        if let injected = testingFsyncResult?() {
            guard injected == -1 else { throw DownloadIssue.storageFailure }
            code = injected
        } else { code = Darwin.fsync(fd) }
        guard code == 0 else { throw DownloadIssue.storageFailure }
        try validateNow()
    }
}

// Shared strict byte inspection for legacy and managed files. Ogg parser/hash
// remain the existing implementations; named object lookup is the only seam.
func downloadInspectFile(fd: Int32, location: URL, named: () throws -> stat) throws -> LocalCopy {
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? input.close() }
    var before = stat()
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
          before.st_size > 0, before.st_size <= 128 * 1024 * 1024 else { throw DownloadIssue.invalidSize }
    try DownloadOgg.validate { try input.read(upToCount: $0) ?? Data() }
    try input.seek(toOffset: 0)
    var hash = SHA256()
    while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty { hash.update(data: chunk) }
    var after = stat()
    guard fstat(fd, &after) == 0 else { throw DownloadIssue.storageFailure }
    let path = try named()
    guard before.st_ino == after.st_ino, after.st_ino == path.st_ino, after.st_dev == path.st_dev,
          before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec, path.st_mode & S_IFMT == S_IFREG else { throw DownloadIssue.storageFailure }
    return LocalCopy(location: location, byteCount: UInt64(after.st_size), contentDigest: hash.finalize().map { String(format: "%02x", $0) }.joined())
}
