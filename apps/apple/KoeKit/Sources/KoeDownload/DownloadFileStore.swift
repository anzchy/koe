import Foundation
import CryptoKit
import Darwin
import KoeSession
import KoeProtocol

public enum DownloadDiskFault: Equatable, Sendable { case none, noSpace, writeFailure, syncFailure, publishFailure; case writeAfter(Int) }
public struct DownloadDirectory: Sendable {
    public let root: URL
    public let fault: DownloadDiskFault
    let faultRecorder: DownloadStorageFaultRecorder?
    var experimentRetainsPrepared = false
    var managedAuthority: ManagedPublicationDirectory?
    func forManaged(_ authority: ManagedPublicationDirectory) throws -> Self {
        guard authority.matches(root) else { throw DownloadIssue.storageFailure }
        var value = self; value.managedAuthority = authority; return value
    }
    func forExperiment(_ mode: DownloadHandoffExperimentMode?) -> Self {
        var value = self; value.experimentRetainsPrepared = mode != nil; return value
    }
    public init(root: URL, fault: DownloadDiskFault = .none, faultRecorder: DownloadStorageFaultRecorder? = nil) throws {
        guard root.isFileURL else { throw DownloadIssue.storageFailure }
        self.root = root.standardizedFileURL; self.fault = fault; self.faultRecorder = faultRecorder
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
    public var identifier: UUID { owner }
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
    private var discarded = false
    private var temporaryRemoved = false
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
            let fd: Int32
            if let authority = directory.managedAuthority {
                fd = try authority.create(partial.lastPathComponent)
            } else {
                try FileManager.default.createDirectory(at: directory.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let attributes = try FileManager.default.attributesOfItem(atPath: directory.root.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw DownloadIssue.storageFailure }
                fd = open(partial.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            }
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } catch {
            directory.faultRecorder?.record(.partCreate, error: error)
            throw DownloadIssue.storageFailure
        }
        if directory.managedAuthority != nil { DownloadLiveTemporaries.register(owner, descriptor: handle.fileDescriptor) }
    }
    deinit { DownloadLiveTemporaries.release(owner); if !discarded && !published && !experimentRetained { removeIncompleteOwnedName() }; try? handle.close() }
    func read(offset: UInt64, count: Int) throws -> Data {
        do { try handle.seek(toOffset: offset); return try handle.read(upToCount: count) ?? Data() }
        catch { throw DownloadIssue.storageFailure }
    }
    func write(offset: UInt64, data: Data) throws {
        var injected = directory.fault == .noSpace || directory.fault == .writeFailure
        if case .writeAfter(let limit) = directory.fault, written + data.count > limit { injected = true }
        guard !injected else {
            directory.faultRecorder?.record(.partWrite, cause: directory.fault == .noSpace ? .insufficientSpace : .ioFailure, injected: true)
            throw DownloadIssue.storageFailure
        }
        do { try handle.seek(toOffset: offset); try handle.write(contentsOf: data); written += data.count }
        catch { directory.faultRecorder?.record(.partWrite, cause: .classify(error)); throw DownloadIssue.storageFailure }
    }
    private func removeIncompleteOwnedName() {
        if let authority = directory.managedAuthority {
            var object = stat()
            if fstat(handle.fileDescriptor, &object) == 0 {
                try? authority.unlinkOwned(partial.lastPathComponent, expectedDevice: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino))
            }
        } else { try? FileManager.default.removeItem(at: partial) }
    }
    func discard() {
        guard !discarded else { return }
        if !experimentRetained { removeIncompleteOwnedName() }
        discarded = true
        try? handle.close()
    }

    func finish(request: DownloadRequest) throws -> LocalCopy {
        try publish(prepare(request: request), revalidate: false)
    }
    func prepare(request: DownloadRequest) throws -> DownloadPreparedPublication {
        guard directory.fault != .syncFailure else {
            directory.faultRecorder?.record(.partSync, cause: .ioFailure, injected: true); throw DownloadIssue.storageFailure
        }
        do { try handle.synchronize() }
        catch { directory.faultRecorder?.record(.partSync, cause: .classify(error)); throw DownloadIssue.storageFailure }
        let fresh = try inspect(partial)
        guard fresh.byteCount == request.entry.byteCount else { throw DownloadIssue.invalidTransfer }
        if request.forceDownload && directory.managedAuthority == nil {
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
        if let authority = directory.managedAuthority { named = try authority.object(partial.lastPathComponent) }
        else { guard lstat(partial.path, &named) == 0 else { throw DownloadIssue.storageFailure } }
        guard fstat(handle.fileDescriptor, &object) == 0,
              object.st_mode & S_IFMT == S_IFREG, named.st_mode & S_IFMT == S_IFREG,
              object.st_dev == named.st_dev, object.st_ino == named.st_ino else { throw DownloadIssue.storageFailure }
        // Prototype ownership starts only after actual strict complete material
        // exists and before any Queue suspension. Never inferred for plain probes.
        experimentRetained = directory.experimentRetainsPrepared || directory.managedAuthority != nil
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
        guard directory.fault != .publishFailure else {
            directory.faultRecorder?.record(.publication, cause: .ioFailure, injected: true); throw DownloadIssue.storageFailure
        }
        observe?(.beforeLink, prepared)
        // No publication/receipt retention policy is inferred from a probe callback.
        // The later managed implementation must provide its own durable barrier.
        guard link(partial.path, destination.path) == 0 else {
            directory.faultRecorder?.record(.publication, cause: .classify(code: errno)); throw DownloadIssue.storageFailure
        }
        published = true
        observe?(.linkedBeforeTemporaryUnlink, prepared)
        try? handle.close()
        if !experimentRetained { try? FileManager.default.removeItem(at: partial) }
        observe?(.afterTemporaryCleanupAttempt, prepared)
        return LocalCopy(location: destination, byteCount: prepared.byteCount, contentDigest: prepared.contentDigest)
    }

    private func inspect(_ url: URL) throws -> LocalCopy {
        if let authority = directory.managedAuthority {
            guard authority.matches(url.deletingLastPathComponent()) else { throw DownloadIssue.storageFailure }
            return try authority.inspect(url.lastPathComponent)
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw DownloadIssue.storageFailure }
        return try downloadInspectFile(fd: fd, location: url) {
            var path = stat(); guard lstat(url.path, &path) == 0 else { throw DownloadIssue.storageFailure }; return path
        }
    }
    func publishManaged(_ material: DownloadPreparedPublication, plan: ManagedPublicationPlan,
                        permit: ManagedDownloadPermit) throws -> ManagedPhysicalPublication {
        do { return try performManagedPublication(material, plan: plan, permit: permit) }
        catch let saved as ManagedPublicationWriteFailure {
            // The formal name exists; only its directory durability is unproven.
            directory.faultRecorder?.record(.directorySync, cause: .unclassified); throw saved
        } catch {
            if directory.fault == .publishFailure { directory.faultRecorder?.record(.publication, cause: .ioFailure, injected: true) }
            else { directory.faultRecorder?.record(.publication, error: error) }
            throw error
        }
    }
    private func performManagedPublication(_ material: DownloadPreparedPublication, plan: ManagedPublicationPlan,
                                           permit: ManagedDownloadPermit) throws -> ManagedPhysicalPublication {
        guard let authority = directory.managedAuthority, material.owner == owner, plan.materialID == owner,
              plan.permitID == permit.id, plan.operationID == permit.operationID, plan.attemptID == permit.attemptID else { throw DownloadIssue.staleAttempt }
        try authority.validateNow()
        let part = try authority.object(partial.lastPathComponent)
        guard part.st_nlink == 1, UInt64(truncatingIfNeeded: part.st_dev) == material.device, UInt64(part.st_ino) == material.inode,
              try inspect(partial) == material.validatedPart else { throw DownloadIssue.storageFailure }
        switch plan.disposition {
        case .reuseVerifiedOriginal(let original):
            try plan.validateOriginal?()
            guard authority.matches(original.location.deletingLastPathComponent()), try inspect(original.location) == original,
                  original.byteCount == material.byteCount, original.contentDigest == material.contentDigest else { throw DownloadIssue.storageFailure }
            let physical = ManagedPhysicalPublication(copy: original, directorySynced: false)
            do { try authority.synchronize(); permit.observe(.directorySynced) }
            catch { throw ManagedPublicationWriteFailure.physicalSaved(physical) }
            return ManagedPhysicalPublication(copy: original, directorySynced: true)
        case .publishNew:
            guard directory.fault != .publishFailure else { throw DownloadIssue.storageFailure }
            permit.observe(.beforePublication)
            try authority.link(partial.lastPathComponent, destination.lastPathComponent)
            published = true; try? handle.close()
            permit.observe(.linkedBeforeUnlink)
            let physical = ManagedPhysicalPublication(copy: LocalCopy(location: destination, byteCount: material.byteCount,
                contentDigest: material.contentDigest), directorySynced: false)
            do { try authority.synchronize(); permit.observe(.directorySynced) }
            catch { throw ManagedPublicationWriteFailure.physicalSaved(physical) }
            return ManagedPhysicalPublication(copy: physical.copy, directorySynced: true)
        }
    }
    func finalizeManaged(_ material: DownloadPreparedPublication, plan: ManagedPublicationPlan,
                         permit: ManagedDownloadPermit) throws {
        do { try performManagedFinalization(material, plan: plan, permit: permit) }
        catch { directory.faultRecorder?.record(.temporaryCleanup, error: error); throw error }
    }
    private func performManagedFinalization(_ material: DownloadPreparedPublication, plan: ManagedPublicationPlan,
                                            permit: ManagedDownloadPermit) throws {
        guard let authority = directory.managedAuthority, material.owner == owner, plan.materialID == owner,
              plan.permitID == permit.id else { throw DownloadIssue.staleAttempt }
        try authority.validateNow()
        if temporaryRemoved {
            // This live owner already removed its exact redundant name. A
            // failed final sync must not require that name to exist again.
            switch plan.disposition {
            case .reuseVerifiedOriginal(let original):
                try plan.validateOriginal?()
                guard try inspect(original.location) == original else { throw DownloadIssue.storageFailure }
            case .publishNew:
                let target = try authority.object(destination.lastPathComponent)
                guard UInt64(truncatingIfNeeded: target.st_dev) == material.device,
                      UInt64(target.st_ino) == material.inode,
                      try inspect(destination).byteCount == material.byteCount,
                      try inspect(destination).contentDigest == material.contentDigest else { throw DownloadIssue.storageFailure }
            }
            try authority.synchronize()
            return
        }
        switch plan.disposition {
        case .reuseVerifiedOriginal(let original):
            permit.observe(.reuseBeforeDiscard)
            try plan.validateOriginal?()
            guard try inspect(original.location) == original else { throw DownloadIssue.storageFailure }
        case .publishNew:
            guard try inspect(destination).contentDigest == material.contentDigest else { throw DownloadIssue.storageFailure }
            let target = try authority.object(destination.lastPathComponent), part = try authority.object(partial.lastPathComponent)
            guard target.st_dev == part.st_dev, target.st_ino == part.st_ino, target.st_nlink == 2, part.st_nlink == 2 else { throw DownloadIssue.storageFailure }
        }
        // Only this live owner's committed, freshly revalidated redundant name.
        // No scanning, abandoned-file cleanup or deletion API; LocalRepair owns committed leftovers.
        guard try inspect(partial) == material.validatedPart else { throw DownloadIssue.storageFailure }
        permit.observe(.beforeTemporaryUnlink)
        if case .reuseVerifiedOriginal(let original) = plan.disposition {
            try plan.validateOriginal?()
            guard try inspect(original.location) == original else { throw DownloadIssue.storageFailure }
        }
        try authority.unlinkOwned(partial.lastPathComponent, expectedDevice: material.device, inode: material.inode)
        temporaryRemoved = true
        try authority.synchronize()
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
