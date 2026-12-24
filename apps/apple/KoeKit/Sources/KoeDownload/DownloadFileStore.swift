import Foundation
import CryptoKit
import Darwin
import KoeSession

public enum DownloadDiskFault: Equatable, Sendable { case none, noSpace, writeFailure, syncFailure, publishFailure }
public struct DownloadDirectory: Sendable {
    public let root: URL
    public let fault: DownloadDiskFault
    public init(root: URL, fault: DownloadDiskFault = .none) throws {
        guard root.isFileURL else { throw DownloadIssue.storageFailure }
        self.root = root.standardizedFileURL; self.fault = fault
    }
}

// Owned synchronously by one reception/actor. Only its own O_EXCL-created partial
// may be removed. No directory-wide cleanup, original deletion or filename reuse.
final class DownloadStagingFile {
    let directory: DownloadDirectory
    let partial: URL
    let destination: URL
    private let handle: FileHandle
    private var published = false
    init(directory: DownloadDirectory) throws {
        self.directory = directory
        let token = UUID().uuidString
        partial = directory.root.appendingPathComponent(".partial-\(token)")
        destination = directory.root.appendingPathComponent("recording-\(token).ogg")
        do {
            try FileManager.default.createDirectory(at: directory.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.root.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw DownloadIssue.storageFailure }
            let fd = open(partial.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DownloadIssue.storageFailure }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } catch { throw DownloadIssue.storageFailure }
    }
    deinit { try? handle.close(); if !published { try? FileManager.default.removeItem(at: partial) } }
    func read(offset: UInt64, count: Int) throws -> Data {
        do { try handle.seek(toOffset: offset); return try handle.read(upToCount: count) ?? Data() }
        catch { throw DownloadIssue.storageFailure }
    }
    func write(offset: UInt64, data: Data) throws {
        guard directory.fault != .noSpace, directory.fault != .writeFailure else { throw DownloadIssue.storageFailure }
        do { try handle.seek(toOffset: offset); try handle.write(contentsOf: data) }
        catch { throw DownloadIssue.storageFailure }
    }
    func discard() { try? handle.close(); try? FileManager.default.removeItem(at: partial) }

    func finish(request: DownloadRequest) throws -> LocalCopy {
        guard directory.fault != .syncFailure else { throw DownloadIssue.storageFailure }
        do { try handle.synchronize() } catch { throw DownloadIssue.storageFailure }
        let fresh = try inspect(partial)
        guard fresh.byteCount == request.entry.byteCount else { throw DownloadIssue.invalidTransfer }
        if request.forceDownload, case .candidate(let candidate) = request.candidate,
           candidate.state == .verified, candidate.sourceIdentity == request.session.identity,
           candidate.entry.originalName == request.entry.originalName,
           candidate.entry.recordedTime == request.entry.recordedTime,
           candidate.entry.byteCount == request.entry.byteCount,
           candidate.location.standardizedFileURL.deletingLastPathComponent() == directory.root {
            // Inspect the actual original again; the candidate's cached digest/state
            // is not proof it still exists or is valid. Any doubt keeps the new copy.
            if let old = try? inspect(candidate.location), old.byteCount == fresh.byteCount,
               old.contentDigest == fresh.contentDigest,
               (try? sameBytes(partial, candidate.location)) == true,
               let stillValid = try? inspect(candidate.location), stillValid == old {
                discard()
                return old
            }
        }
        guard directory.fault != .publishFailure else { throw DownloadIssue.storageFailure }
        // Same-filesystem link is atomic and fails if the destination exists. The
        // complete, validated inode becomes visible without replacing any file.
        guard link(partial.path, destination.path) == 0 else { throw DownloadIssue.storageFailure }
        published = true
        try? handle.close()
        try? FileManager.default.removeItem(at: partial)
        return LocalCopy(location: destination, byteCount: fresh.byteCount, contentDigest: fresh.contentDigest)
    }

    private func inspect(_ url: URL) throws -> LocalCopy {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw DownloadIssue.storageFailure }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size > 0, before.st_size <= 128 * 1024 * 1024 else { throw DownloadIssue.invalidSize }
        try DownloadOgg.validate { try input.read(upToCount: $0) ?? Data() }
        try input.seek(toOffset: 0)
        var hash = SHA256()
        while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty { hash.update(data: chunk) }
        var after = stat(), path = stat()
        guard fstat(fd, &after) == 0, lstat(url.path, &path) == 0,
              before.st_ino == after.st_ino, after.st_ino == path.st_ino, after.st_dev == path.st_dev,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              path.st_mode & S_IFMT == S_IFREG else { throw DownloadIssue.storageFailure }
        return LocalCopy(location: url, byteCount: UInt64(after.st_size),
            contentDigest: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
    private func sameBytes(_ first: URL, _ second: URL) throws -> Bool {
        let a = try FileHandle(forReadingFrom: first), b = try FileHandle(forReadingFrom: second)
        defer { try? a.close(); try? b.close() }
        while true {
            let x = try a.read(upToCount: 65536) ?? Data(), y = try b.read(upToCount: 65536) ?? Data()
            if x != y { return false }
            if x.isEmpty { return true }
        }
    }
}
