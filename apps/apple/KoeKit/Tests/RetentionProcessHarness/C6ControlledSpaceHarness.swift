#if os(macOS)
import Foundation
import Darwin
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

// Real ENOSPC evidence, only on the dedicated small volume the operator names by
// mount path AND device, and marked. Exit 0 means observations were written; it
// is never a verdict on them. The first unexpected fact ends the experiment.
private let c6Serial = "SYNTHETIC-C6-SPACE"
private struct C6Stop: Error { let reason: String }
private enum C6SpaceStage: String, CaseIterable { case capacityPreflight, partWrite, publicationReceipt, publication, registration }
private struct C6Attempt: Encodable {
    let outcome: String
    let copyFact: String
    let firstFault: DownloadStorageFaultRecord?
    let sourceStarts: Int
    let oldCopyIntact: Bool
    let filesWhenFull: [Int]     // [temporary names, formal names]
}
private struct C6Repair: Encodable {
    let registrationsAfterRecheck: Int
    let repairItemsAfterCleanup: Int
    let filesAfterCleanup: [Int]
    let sourceStartsAfterRepair: Int
}
private struct C6SpaceFact: Encodable {
    let stage: String
    let fill: C6FillFact
    let attempt: C6Attempt?      // absent when the step did not finish
    let repair: C6Repair?        // absent when the experiment stopped before it
}
private struct C6SpaceReport: Encodable {
    let schema: String, status: String, stopReason: String?
    let fileSystem: String, volumeBytes: UInt64, fillBudgetPerStage: UInt64, audioBytes: Int
    let facts: [C6SpaceFact]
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
    private let beforeBytes: @Sendable () throws -> Void
    private var starts = 0
    init(_ bytes: Data, beforeBytes: @escaping @Sendable () throws -> Void = {}) { self.bytes = bytes; self.beforeBytes = beforeBytes }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) throws -> DownloadTransferStart {
        starts += 1; try beforeBytes()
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
    static let audioBytes = 262_144

    // nil: not a C6 command. 0 observations written, 1 stopped or failed, 78 refused
    // before anything was written to the volume.
    static func run(_ arguments: [String]) async -> Int32? {
        guard let command = arguments.first, command.hasPrefix("--c6-") else { return nil }
        do {
            switch (command, arguments.count) {
            case ("--c6-controlled-space-v2", 4): return try await experiment(volume: arguments[1], source: arguments[2], output: arguments[3])
            case ("--c6-controlled-space-selfcheck-v1", 3): return try await C6SafetySelfCheck.run(sandbox: arguments[1], output: arguments[2])
            case ("--c6-cleanup-child-v1", 5): return try await C6CleanupChild.run(Array(arguments.dropFirst()))
            default: throw C6Refusal.arguments
            }
        } catch let refusal as C6Refusal { say("C6_REFUSED " + refusal.rawValue, to: .standardError); return 78 }
        catch { say("C6_FAILED", to: .standardError); return 1 }
    }
    static func say(_ line: String, to handle: FileHandle) { handle.write(Data((line + "\n").utf8)) }
    private static func experiment(volume path: String, source: String, output: String) async throws -> Int32 {
        let report = try C6ReportFile.check(output)
        let volume = try C6Volume.accept(path, expectedSource: source, outputDevice: report.parent.device)
        let bytes = try container()
        try report.create()
        let limits = C6FillLimits.experiment(volumeBytes: volume.bytes)
        let end = await C6Sequence.run(C6SpaceStage.allCases) { await observe($0, bytes: bytes, on: volume, limits: limits) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let written = report.write(try encoder.encode(C6SpaceReport(schema: "koe-c6-controlled-space-v2", status: end.stop == nil ? "observed" : "stopped",
            stopReason: end.stop, fileSystem: volume.kind, volumeBytes: volume.bytes, fillBudgetPerStage: limits.bytes, audioBytes: audioBytes, facts: end.facts)))
        guard written, end.stop == nil else { say("C6_CONTROLLED_SPACE_STOPPED", to: .standardError); return 1 }
        say("C6_CONTROLLED_SPACE observed=\(end.facts.count)", to: .standardOutput); return 0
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
                                 recorder: DownloadStorageFaultRecorder, before: () throws -> Void = {}, observer: ManagedPublicationObserver? = nil) async throws -> DownloadReport {
        let session = SessionContext(generation: UUID(), identity: .verifiedSerial(c6Serial), firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let sessions = C6Sessions(session), listing = RecordingListing(sessions: sessions, adapter: C6List(entries: entries))
        _ = try await listing.refresh(); let choice = try await listing.prepareSelection(entries[entry])
        let policy = DownloadRegistrationPolicy(library: library, selection: choice, sessions: sessions, lists: listing, observer: observer)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: root).audioDirectory, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: policy, recorder: recorder))
        let id = try await queue.enqueue(.init(session: choice.session, entry: choice.entry, candidate: choice.candidate, forceDownload: choice.forceDownload))
        let events = await queue.events(for: id); try before(); try await queue.start()
        for try await event in events { if case .finished(let report) = event { await queue.shutdown(); return report } }
        throw C6Stop(reason: "downloadUnfinished")
    }
    private static func observe(_ stage: C6SpaceStage, bytes: Data, on volume: C6Volume, limits: C6FillLimits) async -> (fact: C6SpaceFact, stop: String?) {
        let filler = C6Filler(anchor: volume, name: "filler-" + stage.rawValue, limits: limits, calls: .system)
        var attempt: C6Attempt?, repaired: C6Repair?, stop: String?
        do {
            guard volume.stillBound() else { throw C6Stop(reason: "volumeChanged") }
            let reference = try ManagedLibraryRoot(location: volume.url.appendingPathComponent("library-" + stage.rawValue), libraryID: LibraryID())
            let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-space-\($0)", recordedTime: "20260101000000", byteCount: UInt64(bytes.count)) }
            let source = C6Source(bytes, beforeBytes: { if stage == .partWrite { try proceed(filler) } })
            attempt = try await download(stage, bytes: bytes, reference: reference, entries: entries, source: source, filler: filler)
            filler.remove()
            if let reason = filler.fact().stop { throw C6Stop(reason: reason) } // no reopen, no repair
            guard await volume.hasFree(DownloadStorageAllowance.stateWriteBytes) else { throw C6Stop(reason: "spaceNotReleased") }
            repaired = try await repair(reference, entries: entries, source: source)
        } catch {
            filler.remove() // identity-checked; a refused removal stays visible in the fact
            stop = (error as? C6Stop)?.reason ?? "experimentStepFailed"
        }
        return (.init(stage: stage.rawValue, fill: filler.fact(), attempt: attempt, repair: repaired), stop)
    }
    private static func proceed(_ filler: C6Filler) throws {
        let outcome = filler.fill(); guard outcome == .noSpace else { throw C6Stop(reason: "fill." + outcome.rawValue) }
    }
    private static func download(_ stage: C6SpaceStage, bytes: Data, reference: ManagedLibraryRoot, entries: [RecordingEntry],
                                 source: C6Source, filler: C6Filler) async throws -> C6Attempt {
        let library = try await KoeLibrary.open(.createNew(reference)), audio = LibraryLayout(root: reference).audioDirectory
        guard case .saved(let old) = try await download(library, at: reference, 1, of: entries, source: C6Source(bytes), recorder: .init()).download
        else { throw C6Stop(reason: "controlDownloadFailed") }
        let recorder = DownloadStorageFaultRecorder()
        // These observers cannot throw: a failed fill lets only this one small
        // download finish, then the stop reason ends the experiment.
        let report = try await download(library, at: reference, 0, of: entries, source: source, recorder: recorder,
                                        before: { if stage == .capacityPreflight { try proceed(filler) } }, observer: { phase, _ in
            switch (stage, phase) {
            case (.publicationReceipt, .receiptBefore), (.publication, .beforePublication), (.registration, .directorySynced): filler.fill()
            default: break
            }
        })
        let outcome: String
        switch report.download { case .saved: outcome = "saved"; case .failed(let reason): outcome = "failed.\(reason)"; case .cancelled: outcome = "cancelled" }
        let result = C6Attempt(outcome: outcome, copyFact: report.attemptCopyFact.rawValue, firstFault: recorder.records().first,
            sourceStarts: await source.count(), oldCopyIntact: (try? Data(contentsOf: old.location)) == bytes, filesWhenFull: try names(audio))
        await library.close(); return result
    }
    private static func repair(_ reference: ManagedLibraryRoot, entries: [RecordingEntry], source: C6Source) async throws -> C6Repair {
        let reopened = try await KoeLibrary.open(.openExisting(reference)), repair = LocalRepair(library: reopened)
        for item in try await repair.recheck().items where item.action == .cleanRedundantTemporary { _ = try await repair.cleanRedundantTemporary(item.operationID) }
        let remaining = try await repair.recheck(), final = try names(LibraryLayout(root: reference).audioDirectory)
        var registered = 0
        for entry in entries { registered += try await reopened.candidates(matching: .init(id: SourceID(), verifiedSerial: c6Serial, originalName: entry.originalName, recordedTime: entry.recordedTime, byteCount: entry.byteCount)).count }
        await reopened.close()
        return .init(registrationsAfterRecheck: registered, repairItemsAfterCleanup: remaining.items.count, filesAfterCleanup: final,
                     sourceStartsAfterRepair: await source.count())
    }
}
#endif
