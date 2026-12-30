#if os(macOS)
import Foundation
import Darwin
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

// Real ENOSPC evidence, only on a dedicated small volume that the operator made
// and marked. It refuses every other location before writing a byte. Results are
// observations: which stage the file system really refused is reported, not assumed.
private let c6Serial = "SYNTHETIC-C6-SPACE"
private struct C6Refused: Error {}
private struct C6Setup: Error {}
private enum C6SpaceStage: String, CaseIterable { case capacityPreflight, partWrite, publicationReceipt, publication, registration }
private struct C6SpaceFact: Encodable {
    let stage: String
    let fillerHitENOSPC: Bool
    let freeBytesWhenFull: UInt64
    let outcome: String
    let copyFact: String
    let firstFault: DownloadStorageFaultRecord?
    let sourceStarts: Int
    let oldCopyIntact: Bool
    let filesWhenFull: [Int]     // [temporary names, formal names]
    let fillerRemoved: Bool
    let registrationsAfterRecheck: Int
    let repairItemsAfterCleanup: Int
    let filesAfterCleanup: [Int]
    let sourceStartsAfterRepair: Int
}
private struct C6SpaceReport: Encodable { let schema: String; let fileSystem: String; let volumeBytes: UInt64; let audioBytes: Int; let facts: [C6SpaceFact] }

private final class C6Filler: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var done = false, hit = false, free: UInt64 = .max
    init(_ url: URL) { self.url = url }
    func fill() {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }; done = true
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600); guard fd >= 0 else { hit = errno == ENOSPC; return }
        defer { close(fd) }
        for size in [262_144, 4_096] {
            var chunk = [UInt8](repeating: 0, count: size); arc4random_buf(&chunk, size)
            while true {
                if write(fd, chunk, size) == size { continue }
                hit = errno == ENOSPC; break
            }
        }
        _ = fsync(fd); free = (try? c6Free(url.deletingLastPathComponent())) ?? .max
    }
    func remove() -> Bool { lock.lock(); defer { lock.unlock() }; _ = truncate(url.path, 0); return unlink(url.path) == 0 || errno == ENOENT }
    func result() -> (Bool, UInt64) { lock.lock(); defer { lock.unlock() }; return (hit, free) }
}
private func c6Free(_ url: URL) throws -> UInt64 {
    var info = statfs(); guard statfs(url.path, &info) == 0 else { throw C6Setup() }
    return UInt64(info.f_bavail) * UInt64(info.f_bsize)
}
private actor C6Sessions: SessionProviding {
    let context: SessionContext
    init(_ context: SessionContext) { self.context = context }
    func currentSession() -> SessionContext { context }
    func verify(_ expected: SessionContext) throws { guard expected == context else { throw SessionFailure.staleSession } }
}
private struct C6List: ListingAdapter {
    let entries: [RecordingEntry]
    func independentCount(_ request: ListingRequest) -> ListingCountReply { .init(request: request, count: entries.count) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        let text: String = request.range.map { index -> String in
            let entry = entries[index - 1]; return "\(index),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }.joined()
        return .init(request: request, notifications: [try Frame(command: 0x0043, body: Data(text.utf8)).encoded()])
    }
}
private actor C6Source: DownloadSource {
    private let bytes: Data
    private let beforeBytes: @Sendable () -> Void
    private var starts = 0
    init(_ bytes: Data, beforeBytes: @escaping @Sendable () -> Void = {}) { self.bytes = bytes; self.beforeBytes = beforeBytes }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        starts += 1; beforeBytes()
        func u32(_ n: Int) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }) }
        let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        pair.continuation.yield(.bytes(attempt: attempt, try Frame(command: 0x0245, body: u32(bytes.count)).encoded()))
        for start in stride(from: 0, to: bytes.count, by: 4_096) {
            let end = min(bytes.count, start + 4_096)
            pair.continuation.yield(.bytes(attempt: attempt, try Frame(command: 0x0345, body: u32(end) + bytes.subdata(in: start..<end)).encoded()))
        }
        pair.continuation.yield(.bytes(attempt: attempt, try Frame(command: 0x0445, body: u32(bytes.count)).encoded()))
        pair.continuation.yield(.windowEnded(attempt: attempt)); pair.continuation.finish()
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) {}
    func count() -> Int { starts }
}

enum C6ControlledSpaceHarness {
    static let marker = ".koe-c6-controlled-space-v1", markerBytes = Data("koe-c6-controlled-space-v1\n".utf8)
    static let largestVolume: UInt64 = 64 * 1_048_576, audioBytes = 262_144

    // nil: not this harness's command. 0 observed, 1 failed, 78 refused.
    static func run(_ arguments: [String]) async -> Int32? {
        guard arguments.first == "--c6-controlled-space-v1" else { return nil }
        do {
            guard arguments.count == 3 else { throw C6Refused() }
            let volume = URL(fileURLWithPath: arguments[1], isDirectory: true), output = URL(fileURLWithPath: arguments[2])
            let (kind, size) = try accept(volume, output: output)
            let bytes = try container(); var facts: [C6SpaceFact] = []
            for stage in C6SpaceStage.allCases { facts.append(try await observe(stage, bytes: bytes, on: volume)) }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(C6SpaceReport(schema: "koe-c6-controlled-space-v1", fileSystem: kind, volumeBytes: size, audioBytes: audioBytes, facts: facts))
                .write(to: output, options: .withoutOverwriting)
            print("C6_CONTROLLED_SPACE observed=\(facts.count)"); return 0
        } catch is C6Refused { FileHandle.standardError.write(Data("C6_CONTROLLED_SPACE_REFUSED\n".utf8)); return 78 }
        catch { FileHandle.standardError.write(Data("C6_CONTROLLED_SPACE_FAILED\n".utf8)); return 1 }
    }
    private static func accept(_ volume: URL, output: URL) throws -> (String, UInt64) {
        var info = statfs(), here = stat(), system = stat(), report = stat()
        guard statfs(volume.path, &info) == 0, lstat(volume.path, &here) == 0, stat("/System/Volumes/Data", &system) == 0,
              stat(output.deletingLastPathComponent().path, &report) == 0 else { throw C6Refused() }
        let mount = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let kind = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let size = UInt64(info.f_blocks) * UInt64(info.f_bsize), allowed: Set = [marker, ".Trashes", ".fseventsd", ".Spotlight-V100", ".DS_Store"]
        guard mount == volume.path, here.st_mode & S_IFMT == S_IFDIR, here.st_dev != system.st_dev, here.st_dev != report.st_dev,
              size <= largestVolume, try Data(contentsOf: volume.appendingPathComponent(marker)) == markerBytes,
              Set(try FileManager.default.contentsOfDirectory(atPath: volume.path)).isSubset(of: allowed) else { throw C6Refused() }
        return (kind, size)
    }
    private static func names(_ audio: URL) throws -> [Int] {
        let all = try FileManager.default.contentsOfDirectory(atPath: audio.path)
        return [all.filter { $0.hasPrefix(".partial-") }.count, all.filter { $0.hasSuffix(".ogg") }.count]
    }
    private static func container() throws -> Data {
        // Synthetic pages with valid structure and checksums; not playable audio.
        var result = Data(), sequence = 0
        while result.count < audioBytes {
            var left = min(65_307, audioBytes - result.count), body = 0
            while 27 + body / 255 + 1 + body < left { body += 1 }
            if 27 + body / 255 + 1 + body > left { body -= 1 }
            left = 27 + body / 255 + 1 + body
            body = min(body, 255 * 255 - 1)
            let last = result.count + 27 + body / 255 + 1 + body >= audioBytes - 28
            var page = [UInt8](repeating: 0, count: 27); page.replaceSubrange(0..<4, with: Array("OggS".utf8))
            page[5] = (sequence == 0 ? 2 : 0) | (last ? 4 : 0); page[14] = 6
            for i in 0..<4 { page[18 + i] = UInt8(truncatingIfNeeded: sequence >> (i * 8)) }
            page[26] = UInt8(body / 255 + 1)
            page += [UInt8](repeating: 255, count: body / 255) + [UInt8(body % 255)] + (0..<body).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ sequence) }
            let checksum = DownloadOgg.pageChecksum(page)
            for i in 0..<4 { page[22 + i] = UInt8(truncatingIfNeeded: checksum >> (i * 8)) }
            result.append(contentsOf: page); sequence += 1
            if last { break }
        }
        try DownloadOgg.validate(result); return result
    }
    private static func download(_ library: KoeLibrary, at root: ManagedLibraryRoot, _ entry: Int, of entries: [RecordingEntry], source: C6Source,
                                 recorder: DownloadStorageFaultRecorder, before: () -> Void = {}, observer: ManagedPublicationObserver? = nil) async throws -> DownloadReport {
        let session = SessionContext(generation: UUID(), identity: .verifiedSerial(c6Serial), firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let sessions = C6Sessions(session), listing = RecordingListing(sessions: sessions, adapter: C6List(entries: entries))
        _ = try await listing.refresh(); let choice = try await listing.prepareSelection(entries[entry])
        let policy = DownloadRegistrationPolicy(library: library, selection: choice, sessions: sessions, lists: listing, observer: observer)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: root).audioDirectory, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: policy, recorder: recorder))
        let id = try await queue.enqueue(.init(session: choice.session, entry: choice.entry, candidate: choice.candidate, forceDownload: choice.forceDownload))
        let events = await queue.events(for: id); before(); try await queue.start()
        for try await event in events { if case .finished(let report) = event { await queue.shutdown(); return report } }
        throw C6Setup()
    }
    private static func observe(_ stage: C6SpaceStage, bytes: Data, on volume: URL) async throws -> C6SpaceFact {
        let reference = try ManagedLibraryRoot(location: volume.appendingPathComponent("library-" + stage.rawValue), libraryID: LibraryID())
        let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-space-\($0)", recordedTime: "20260101000000", byteCount: UInt64(bytes.count)) }
        let library = try await KoeLibrary.open(.createNew(reference)), audio = LibraryLayout(root: reference).audioDirectory
        guard case .saved(let old) = try await download(library, at: reference, 1, of: entries, source: C6Source(bytes), recorder: .init()).download else { throw C6Setup() }
        let filler = C6Filler(volume.appendingPathComponent("filler-" + stage.rawValue)), recorder = DownloadStorageFaultRecorder()
        defer { _ = filler.remove() }
        let source = C6Source(bytes, beforeBytes: { if stage == .partWrite { filler.fill() } })
        let report = try await download(library, at: reference, 0, of: entries, source: source, recorder: recorder, before: { if stage == .capacityPreflight { filler.fill() } }, observer: { phase, _ in
            switch (stage, phase) {
            case (.publicationReceipt, .receiptBefore), (.publication, .beforePublication), (.registration, .directorySynced): filler.fill()
            default: break
            }
        })
        let outcome: String
        switch report.download { case .saved: outcome = "saved"; case .failed(let reason): outcome = "failed.\(reason)"; case .cancelled: outcome = "cancelled" }
        let (hit, free) = filler.result(), full = try names(audio), starts = await source.count(), intact = (try? Data(contentsOf: old.location)) == bytes
        let removed = filler.remove(); await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(reference)), repair = LocalRepair(library: reopened)
        for item in try await repair.recheck().items where item.action == .cleanRedundantTemporary { _ = try await repair.cleanRedundantTemporary(item.operationID) }
        let remaining = try await repair.recheck(), final = try names(audio)
        var registered = 0
        for entry in entries { registered += try await reopened.candidates(matching: .init(id: SourceID(), verifiedSerial: c6Serial, originalName: entry.originalName, recordedTime: entry.recordedTime, byteCount: entry.byteCount)).count }
        await reopened.close()
        return .init(stage: stage.rawValue, fillerHitENOSPC: hit, freeBytesWhenFull: free, outcome: outcome, copyFact: report.attemptCopyFact.rawValue,
            firstFault: recorder.records().first, sourceStarts: starts, oldCopyIntact: intact, filesWhenFull: full, fillerRemoved: removed,
            registrationsAfterRecheck: registered, repairItemsAfterCleanup: remaining.items.count, filesAfterCleanup: final, sourceStartsAfterRepair: await source.count())
    }
}
#endif
