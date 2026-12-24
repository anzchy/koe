import Foundation
import CryptoKit
import Darwin
import KoeSession
import KoeProtocol

public enum DownloadDiskFault: Equatable, Sendable { case none, noSpace, writeFailure, syncFailure, publishFailure; case writeAfter(Int) }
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
    private var written = 0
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
        if case .writeAfter(let limit) = directory.fault, written + data.count > limit { throw DownloadIssue.storageFailure }
        do { try handle.seek(toOffset: offset); try handle.write(contentsOf: data); written += data.count }
        catch { throw DownloadIssue.storageFailure }
    }
    func discard() { try? handle.close(); try? FileManager.default.removeItem(at: partial) }

    func finish(request: DownloadRequest) throws -> LocalCopy {
        guard directory.fault != .syncFailure else { throw DownloadIssue.storageFailure }
        do { try handle.synchronize() } catch { throw DownloadIssue.storageFailure }
        let fresh = try inspect(partial)
        guard fresh.byteCount == request.entry.byteCount else { throw DownloadIssue.invalidTransfer }
        if request.forceDownload {
            let candidates: [CandidateCopy]
            switch request.candidate {
            case .none: candidates = []
            case .candidate(let copy): candidates = [copy]
            case .ambiguous(let copies): candidates = copies
            }
            var matchingOriginals: [LocalCopy] = []
            var uncertainOriginal = false
            for candidate in candidates where candidate.sourceIdentity == request.session.identity && downloadSameMetadata(candidate.entry, request.entry) {
                guard candidate.state == .verified,
                      candidate.location.standardizedFileURL.deletingLastPathComponent() == directory.root,
                      let old = try? inspect(candidate.location) else { uncertainOriginal = true; continue }
                if old.byteCount == fresh.byteCount, old.contentDigest == fresh.contentDigest,
                   (try? sameBytes(partial, candidate.location)) == true { matchingOriginals.append(old) }
            }
            // Preserve all originals. Missing/damaged/unknown candidates require
            // keeping the new complete copy, even if another candidate matches.
            if !uncertainOriginal, let original = matchingOriginals.first {
                let rechecked = matchingOriginals.allSatisfy { (try? inspect($0.location)) == $0 }
                if rechecked { discard(); return original }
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
        let firstFD = open(first.path, O_RDONLY | O_NOFOLLOW)
        guard firstFD >= 0 else { throw DownloadIssue.storageFailure }
        let a = FileHandle(fileDescriptor: firstFD, closeOnDealloc: true)
        let secondFD = open(second.path, O_RDONLY | O_NOFOLLOW)
        guard secondFD >= 0 else { try? a.close(); throw DownloadIssue.storageFailure }
        let b = FileHandle(fileDescriptor: secondFD, closeOnDealloc: true)
        defer { try? a.close(); try? b.close() }
        while true {
            let x = try a.read(upToCount: 65536) ?? Data(), y = try b.read(upToCount: 65536) ?? Data()
            if x != y { return false }
            if x.isEmpty { return true }
        }
    }
}


// Reuse the shared strict list/date parser without depending on #13's implementation.
// These are in-memory synthetic frames, not requests sent to a device.
func downloadMetadata(_ entry: KoeProtocol.RecordingEntry) throws -> KoeProtocol.RecordingEntry {
    let body = Data("1,\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);".utf8)
    let wire = try KoeProtocol.Frame(command: 0x43, body: body).encoded()
    guard let normalized = try KoeProtocol.ListResponse.decode(notifications: [wire], independentCount: 1).first else { throw DownloadIssue.invalidTransfer }
    return normalized
}
func downloadSameMetadata(_ first: KoeProtocol.RecordingEntry, _ second: KoeProtocol.RecordingEntry) -> Bool {
    guard let a = try? downloadMetadata(first), let b = try? downloadMetadata(second) else { return false }
    return a.originalName == b.originalName && a.recordedTime == b.recordedTime && a.byteCount == b.byteCount
}
