import Foundation
import CryptoKit
import Darwin
import KoeSession
import KoeProtocol

public enum DownloadDiskFault: Equatable, Sendable { case none, noSpace, writeFailure, syncFailure, publishFailure; case writeAfter(Int) }
public struct DownloadDirectory: Sendable {
    public let root: URL
    public let fault: DownloadDiskFault
    var experimentRetainsPrepared = false
    func forExperiment(_ mode: DownloadHandoffExperimentMode?) -> Self {
        var value = self; value.experimentRetainsPrepared = mode != nil; return value
    }
    public init(root: URL, fault: DownloadDiskFault = .none) throws {
        guard root.isFileURL else { throw DownloadIssue.storageFailure }
        self.root = root.standardizedFileURL; self.fault = fault
    }
}

// An opaque observation of actual validated staging material. Only the real
// file store constructs it; it is not a caller-asserted completeness flag.
public enum DownloadPreparedDisposition: Sendable {
    case publishNew
    case reuseVerifiedOriginal(LocalCopy)
}
public struct DownloadPreparedPublication: Sendable {
    public let partialLocation: URL
    public let byteCount: UInt64
    public let contentDigest: String
    public let destination: URL
    fileprivate let validatedPart: LocalCopy
    public let device: UInt64
    public let inode: UInt64
    public let disposition: DownloadPreparedDisposition
    fileprivate let owner: UUID
    fileprivate init(partial: LocalCopy, destination: URL, device: UInt64, inode: UInt64,
                     disposition: DownloadPreparedDisposition, owner: UUID) {
        self.partialLocation = partial.location; self.byteCount = partial.byteCount; self.contentDigest = partial.contentDigest
        self.validatedPart = partial; self.destination = destination; self.device = device
        self.inode = inode; self.disposition = disposition; self.owner = owner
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
    private var experimentRetained = false
    private let owner = UUID()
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
    deinit { try? handle.close(); if !published && !experimentRetained { try? FileManager.default.removeItem(at: partial) } }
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
    func discard() {
        try? handle.close()
        if !experimentRetained { try? FileManager.default.removeItem(at: partial) }
    }

    func finish(request: DownloadRequest) throws -> LocalCopy {
        try publish(prepare(request: request), revalidate: false)
    }
    func prepare(request: DownloadRequest) throws -> DownloadPreparedPublication {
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
                if rechecked { return try material(fresh, disposition: .reuseVerifiedOriginal(original)) }
            }
        }
        return try material(fresh, disposition: .publishNew)
    }
    private func material(_ fresh: LocalCopy, disposition: DownloadPreparedDisposition) throws -> DownloadPreparedPublication {
        var object = stat(), named = stat()
        guard fstat(handle.fileDescriptor, &object) == 0, lstat(partial.path, &named) == 0,
              object.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
              object.st_dev == named.st_dev, object.st_ino == named.st_ino else { throw DownloadIssue.storageFailure }
        // Prototype ownership starts only after actual strict complete material
        // exists and before any Queue suspension. Never inferred for plain probes.
        experimentRetained = directory.experimentRetainsPrepared
        return DownloadPreparedPublication(partial: fresh, destination: destination,
            device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino), disposition: disposition, owner: owner)
    }
    func publish(_ prepared: DownloadPreparedPublication, revalidate: Bool = true,
                 observe: ((DownloadPublicationProbePhase, DownloadPreparedPublication) -> Void)? = nil) throws -> LocalCopy {
        guard prepared.owner == owner, prepared.partialLocation == partial, prepared.destination == destination else { throw DownloadIssue.staleAttempt }
        if revalidate {
            var object = stat()
            guard lstat(partial.path, &object) == 0, UInt64(truncatingIfNeeded: object.st_dev) == prepared.device,
                  UInt64(object.st_ino) == prepared.inode, try inspect(partial) == prepared.validatedPart else { throw DownloadIssue.storageFailure }
        }
        if case .reuseVerifiedOriginal(let original) = prepared.disposition {
            observe?(.beforeReuseDiscard, prepared)
            if revalidate {
                guard try inspect(original.location) == original,
                      try sameBytes(partial, original.location) else { throw DownloadIssue.storageFailure }
            }
            discard(); observe?(.afterReuseDiscard, prepared)
            return original
        }
        guard directory.fault != .publishFailure else { throw DownloadIssue.storageFailure }
        observe?(.beforeLink, prepared)
        // No publication/receipt retention policy is inferred from a probe callback.
        // The later managed implementation must provide its own durable barrier.
        guard link(partial.path, destination.path) == 0 else { throw DownloadIssue.storageFailure }
        published = true
        observe?(.linkedBeforeTemporaryUnlink, prepared)
        try? handle.close()
        if !experimentRetained { try? FileManager.default.removeItem(at: partial) }
        observe?(.afterTemporaryCleanupAttempt, prepared)
        return LocalCopy(location: destination, byteCount: prepared.byteCount, contentDigest: prepared.contentDigest)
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
