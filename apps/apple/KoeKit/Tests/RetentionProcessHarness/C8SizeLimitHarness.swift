#if os(macOS)
import CryptoKit
import Foundation
import Darwin
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

// Measures one real recording at the 128 MiB limit, or checks that one byte more is
// refused. `outside` checks each refusal on its own and names every one that failed
// in `brokenChecks`; the exit code is 0 only when none did.
// Run by hand in a release build, one process per case, so that time and peak
// memory belong to that case alone. It is not part of `swift test`: the checksum
// is computed bit by bit and is far slower in a debug build.
//   RetentionProcessHarness --c8-size-limit-v1 inside|outside
private let c8LimitSerial = "SYNTHETIC-C8-SIZE"
private struct C8LimitReport: Encodable {
    let schema = "koe-c8-size-limit-v1"
    let build: String
    let scenario: String
    let bytes: UInt64
    let limitBytes: UInt64
    var outcome = "unexpected"
    var listReady = false
    var listFailure: String?
    var selectionRefusal: String?     // outside only; nil: the selection was accepted
    var queueRefusal: String?         // outside only; nil: the queue accepted it
    var brokenChecks: [String]?       // outside only: list, selection, queue, traffic
    var requestsSent = 0
    var filesLeft = 0
    var downloadSeconds: Double?      // request to registered
    var candidateSeconds: Double?     // prepareSelection for the saved copy
    var candidateResult: String?
    var contentMatches: Bool?
    var peakBytesAtStart = 0
    var peakBytesAfterDownload: Int?
    var peakBytesAtEnd = 0
}
private func c8LimitSeconds(_ value: Duration) -> Double {
    Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
}
private func c8LimitPeak() -> Int {
    var usage = rusage()
    return getrusage(RUSAGE_SELF, &usage) == 0 ? usage.ru_maxrss : -1
}
private func c8LittleEndian(_ value: UInt32) -> Data {
    Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
}

// Ogg pages made one at a time, so the card side never holds the whole file.
// Valid structure and checksums with filler content; not playable audio.
private struct C8Pages {
    private static let fullPage = 61_708
    private var left: Int
    private var sequence: UInt32 = 0
    init(total: Int) { left = total }
    mutating func next() -> Data? {
        guard left > 0 else { return nil }
        let last = left <= 65_024
        let size = last ? left : Self.fullPage
        var payload = size - 28
        payload -= payload / 256 // one length byte for every 255 content bytes, plus one
        let table = [UInt8](repeating: 255, count: payload / 255) + [UInt8(payload % 255)]
        let first: UInt8 = sequence == 0 ? 2 : 0, end: UInt8 = last ? 4 : 0
        var page: [UInt8] = Array("OggS".utf8)
        page += [0, first | end, 0, 0, 0, 0, 0, 0, 0, 0, 0x78, 0x56, 0x34, 0x12]
        page += [UInt8](c8LittleEndian(sequence))
        page += [0, 0, 0, 0, UInt8(table.count)]
        page += table
        page += [UInt8](repeating: 65, count: payload)
        page.replaceSubrange(22..<26, with: [UInt8](c8LittleEndian(DownloadOgg.pageChecksum(page))))
        left -= page.count; sequence += 1
        return Data(page)
    }
}
private actor C8LimitFeeder {
    private let attempt: UUID, total: Int
    private var pages: C8Pages
    private var pending = Data(), sent = 0, started = false, finished = false, ended = false
    private var hash = SHA256()
    init(attempt: UUID, total: Int) { self.attempt = attempt; self.total = total; pages = C8Pages(total: total) }
    // Called only when the queue wants more, so nothing piles up in between.
    func next() throws -> DownloadInput? {
        let size = c8LittleEndian(UInt32(total))
        if !started { started = true; return .bytes(attempt: attempt, try Frame(command: 0x0245, body: size).encoded()) }
        let step = FrameDecoder.maximumBodyBytes - 4
        while pending.count < step, let page = pages.next() { hash.update(data: page); pending.append(page) }
        if !pending.isEmpty {
            let chunk = Data(pending.prefix(step))
            pending = Data(pending.dropFirst(chunk.count)); sent += chunk.count
            return .bytes(attempt: attempt, try Frame(command: 0x0345, body: c8LittleEndian(UInt32(sent)) + chunk).encoded())
        }
        if !finished { finished = true; return .bytes(attempt: attempt, try Frame(command: 0x0445, body: size).encoded()) }
        if !ended { ended = true; return .windowEnded(attempt: attempt) }
        return nil
    }
    func digest() -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
}
private actor C8LimitSource: DownloadSource {
    private var feeders: [C8LimitFeeder] = []
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged } // the policy still checks the live list
    func begin(_ request: DownloadRequest, attempt: UUID) -> DownloadTransferStart {
        let feeder = C8LimitFeeder(attempt: attempt, total: Int(request.entry.byteCount))
        feeders.append(feeder)
        return DownloadTransferStart(outcome: .sent, input: AsyncThrowingStream(unfolding: { try await feeder.next() }))
    }
    func end(attempt: UUID) {}
    func requests() -> Int { feeders.count }
    func digest() async -> String? { await feeders.first?.digest() }
}
private struct C8LimitSessions: SessionProviding {
    let context: SessionContext
    func currentSession() async throws -> SessionContext { context }
    func verify(_ expected: SessionContext) async throws { guard expected == context else { throw SessionFailure.staleSession } }
}
private struct C8LimitList: ListingAdapter {
    let entry: RecordingEntry
    func independentCount(_ request: ListingRequest) async throws -> ListingCountReply { .init(request: request, count: 1) }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        let text = "1,\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        return .init(request: request, notifications: [try Frame(command: 0x0043, body: Data(text.utf8)).encoded()])
    }
}

enum C8SizeLimitHarness {
    // nil: not this command. 0 as expected, 1 otherwise, 64 wrong arguments.
    static func run(_ arguments: [String]) async -> Int32? {
        guard arguments.first == "--c8-size-limit-v1" else { return nil }
        guard arguments.count == 2, ["inside", "outside"].contains(arguments[1]) else { return 64 }
        let sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("koe-c8-size-" + UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: sandbox) } // only the directory made above
            let inside = arguments[1] == "inside"
            var report = try await measure(inside: inside, sandbox: sandbox)
            report.peakBytesAtEnd = c8LimitPeak()
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            FileHandle.standardOutput.write(Data("C8_SIZE_LIMIT ".utf8) + (try encoder.encode(report)) + Data([10]))
            return report.outcome == (inside ? "registered" : "refused") ? 0 : 1
        } catch {
            FileHandle.standardError.write(Data("C8_SIZE_LIMIT_FAILED\n".utf8)); return 1
        }
    }
    private static func measure(inside: Bool, sandbox: URL) async throws -> C8LimitReport {
        #if DEBUG
        let build = "debug"
        #else
        let build = "release"
        #endif
        let limit = ReceiveLimits.maximumFileBytes, size = inside ? limit : limit + 1
        var report = C8LimitReport(build: build, scenario: inside ? "inside" : "outside", bytes: size, limitBytes: limit)
        report.peakBytesAtStart = c8LimitPeak()
        let root = try ManagedLibraryRoot(location: sandbox.appendingPathComponent("library", isDirectory: true), libraryID: LibraryID())
        let library = try await KoeLibrary.open(.createNew(root)), audio = LibraryLayout(root: root).audioDirectory
        let entry = RecordingEntry(index: "1", originalName: "synthetic-c8-size", recordedTime: "20260101000000", byteCount: size)
        let context = SessionContext(generation: UUID(), identity: .verifiedSerial(c8LimitSerial),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let sessions = C8LimitSessions(context: context), source = C8LimitSource()
        let listing = RecordingListing(sessions: sessions, adapter: C8LimitList(entry: entry), inventory: LibraryCandidateInventory(library: library))
        let list = try await listing.refresh()
        report.listReady = list.isDownloadReady
        report.listFailure = list.failure.map { String(describing: $0) }

        guard inside else {
            // The list stays usable: an oversized recording is listed, not hidden.
            var broken: [String] = []
            if !report.listReady { broken.append("list") }
            // First refusal: it cannot be selected, and the reason is its size.
            var selectionHeld = false
            do { _ = try await listing.prepareSelection(entry) }
            catch {
                report.selectionRefusal = String(describing: error)
                selectionHeld = error as? ListingFailure == .exceedsFileLimit
            }
            if !selectionHeld { broken.append("selection") }
            // Second refusal: the queue, asked directly as if the selection had passed.
            let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: audio))
            var queueHeld = false, admitted: UUID?
            do { admitted = try await queue.enqueue(DownloadRequest(session: context, entry: entry, candidate: .none)) }
            catch {
                report.queueRefusal = String(describing: error)
                queueHeld = error as? DownloadIssue == .invalidSize
            }
            if !queueHeld { broken.append("queue") }
            // Third: nothing is sent or written. An item the queue let in is really
            // started, so that the counts below show what would have happened.
            if let admitted {
                let events = await queue.events(for: admitted)
                do { try await queue.start(); for try await _ in events {} } catch {} // the counts decide
            }
            await queue.shutdown()
            report.requestsSent = await source.requests()
            report.filesLeft = try FileManager.default.contentsOfDirectory(atPath: audio.path).count
            if report.requestsSent != 0 || report.filesLeft != 0 { broken.append("traffic") }
            report.brokenChecks = broken
            if broken.isEmpty { report.outcome = "refused" }
            await library.close()
            return report
        }

        let clock = ContinuousClock(), selection = try await listing.prepareSelection(entry)
        let policy = DownloadRegistrationPolicy(library: library, selection: selection, sessions: sessions, lists: listing)
        // Default clock and time limits, as in the product.
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: audio), managedPolicy: policy)
        let item = try await queue.enqueue(DownloadRequest(session: selection.session, entry: selection.entry, candidate: selection.candidate))
        let events = await queue.events(for: item), started = clock.now
        try await queue.start()
        var result: DownloadReport?
        for try await event in events { if case .finished(let value) = event { result = value } }
        report.downloadSeconds = c8LimitSeconds(started.duration(to: clock.now))
        report.peakBytesAfterDownload = c8LimitPeak()
        await queue.shutdown()
        report.requestsSent = await source.requests()
        report.filesLeft = try FileManager.default.contentsOfDirectory(atPath: audio.path).count
        if let result, case .saved(let copy) = result.download, result.registration?.permitsContinuation == true {
            let sent = await source.digest()
            report.contentMatches = copy.byteCount == size && copy.contentDigest == sent
            if report.contentMatches == true, report.requestsSent == 1, report.filesLeft == 1 { report.outcome = "registered" }
        }
        // Choosing the same recording again reads and checks the whole copy,
        // and that has to fit in the default 10 second inventory limit.
        let checked = clock.now
        do {
            let again = try await listing.prepareSelection(entry)
            report.candidateResult = again.downloadRequired ? "downloadRequired" : "alreadySaved"
        } catch { report.candidateResult = "refused:" + String(describing: error) }
        report.candidateSeconds = c8LimitSeconds(checked.duration(to: clock.now))
        if report.candidateResult != "alreadySaved" { report.outcome = "unexpected" }
        await library.close()
        return report
    }
}
#endif
