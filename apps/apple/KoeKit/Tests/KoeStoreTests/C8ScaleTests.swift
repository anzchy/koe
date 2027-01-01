#if os(macOS)
import Foundation
import CryptoKit
import Darwin
import Testing
import KoeDownload
import KoeProtocol
import KoeSession
import KoeTestSupport
@testable import KoeStore

// 1,000 registered recordings and a card list with the same 1,000 entries, from
// the real library to prepareSelection under the default ListingConfiguration.
let c8ScaleCount = ReceiveLimits.maximumListCount

struct C8ScaleSelection: Codable, Sendable {
    let index: Int
    let state: String
    let downloadRequired: Bool
    let inventorySeconds: Double // the part covered by the product's 10 second limit
    let prepareSeconds: Double   // includes reading the complete list again
}
struct C8ScaleReply: Codable, Sendable {
    let windowSize: Int
    let limitSeconds: Double
    let listSeconds: Double
    let selections: [C8ScaleSelection]
    let peakBytesBefore: Int
    let peakBytesAfter: Int
}
private func c8Seconds(_ value: Duration) -> Double {
    Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
}
private func c8PeakBytes() -> Int {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
    return usage.ru_maxrss // bytes on macOS
}
private func c8ScaleEntries(_ count: Int) throws -> [RecordingEntry] {
    let size = UInt64(try c4ProcessPayload(0).count)
    return (0..<count).map { index -> RecordingEntry in
        RecordingEntry(index: String(index + 1), originalName: "synthetic-c8-scale-\(index)", recordedTime: "20260101000000", byteCount: size)
    }
}

// Times the real inventory. Every answer and error still comes from it.
private actor C8InventoryTimes {
    private var values: [Double] = []
    func add(_ value: Double) { values.append(value) }
    func last() -> Double? { values.last }
}
private struct C8TimedInventory: TargetedCandidateInventory {
    let base: LibraryCandidateInventory
    let times: C8InventoryTimes
    func copies() async throws -> [CandidateCopy] { try await base.copies() }
    func copies(for entry: RecordingEntry, source: IdentityEvidence) async throws -> [CandidateCopy] {
        let clock = ContinuousClock(), started = clock.now
        let result = try await base.copies(for: entry, source: source)
        await times.add(c8Seconds(started.duration(to: clock.now)))
        return result
    }
}

// Child side: a process that does only this, so its peak memory is meaningful.
func c8MeasureScale(_ request: C8ChildRequest, reply: URL) async throws {
    guard let count = request.scaleCount, count > 2 else { throw C8Setup.fixture }
    let clock = ContinuousClock(), configuration = ListingConfiguration(), before = c8PeakBytes()
    let library = try await KoeLibrary.open(.openExisting(request.root)), times = C8InventoryTimes()
    let inventory = C8TimedInventory(base: LibraryCandidateInventory(library: library), times: times)
    let listStarted = clock.now
    let card = try await C8Card.make(inventory: inventory, entries: try c8ScaleEntries(count))
    let listSeconds = c8Seconds(listStarted.duration(to: clock.now))
    var selections: [C8ScaleSelection] = []
    for index in [0, count / 2, count - 1] {
        let started = clock.now
        let value = try await card.select(index)
        let seconds = c8Seconds(started.duration(to: clock.now))
        guard let state = c8CandidateState(value), let inventorySeconds = await times.last() else { throw C8Setup.fixture }
        selections.append(.init(index: index, state: String(describing: state), downloadRequired: value.downloadRequired,
                                inventorySeconds: inventorySeconds, prepareSeconds: seconds))
    }
    await library.close()
    let result = C8ScaleReply(windowSize: configuration.windowSize, limitSeconds: c8Seconds(configuration.responseTimeout),
        listSeconds: listSeconds, selections: selections, peakBytesBefore: before, peakBytesAfter: c8PeakBytes())
    try JSONEncoder().encode(result).write(to: reply, options: .withoutOverwriting)
}

// Cancels one task from inside the library's real file inspection.
private final class C8CancelOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    private var fired = false
    func arm(_ value: @escaping @Sendable () -> Void) { lock.lock(); defer { lock.unlock() }; action = value }
    func fire() {
        lock.lock()
        let value = action
        action = nil
        if value != nil { fired = true }
        lock.unlock()
        value?()
    }
    func didFire() -> Bool { lock.lock(); defer { lock.unlock() }; return fired }
}

@Suite(.storeExecutor) struct C8ScaleTests {
    // Same rows and files as public registration writes, in one transaction.
    private func seed(_ box: C8Sandbox) async throws {
        let library = try await KoeLibrary.open(.createNew(box.root))
        try await TaskJournalStore(library: library).prepare()
        await library.close()
        let bytes = try c4ProcessPayload(0), entries = try c8ScaleEntries(c8ScaleCount)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var requests: [(value: CompleteCopyRegistration, json: Data)] = []
        for entry in entries {
            let copy = CopyID(), path = try ManagedRelativePath("audio/" + copy.rawValue.uuidString.lowercased() + ".ogg")
            let source = RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-C8-OFFLINE", originalName: entry.originalName,
                                         recordedTime: entry.recordedTime, byteCount: entry.byteCount)
            let value = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(), source: source,
                copy: LibraryCopy(id: copy, relativePath: path, byteCount: entry.byteCount, sha256: digest, evidence: .p1StrictOgg),
                title: c8Title)
            requests.append((value, try encoder.encode(value)))
            try bytes.write(to: box.file(value.copy), options: .withoutOverwriting)
        }
        try c4Database(box.root) { db in
            for (value, json) in requests {
                let recording = LibraryDatabase.key(value.recordingID), source = LibraryDatabase.key(value.source.id)
                let copy = LibraryDatabase.key(value.copy.id), size = Int64(value.copy.byteCount)
                try db.execute(sql: "INSERT INTO logical_recordings VALUES(?,?)", arguments: [recording, value.title])
                try db.execute(sql: "INSERT INTO recording_sources VALUES(?,?,?,?,?,?)", arguments: [
                    source, recording, value.source.verifiedSerial, value.source.originalName, value.source.recordedTime, size])
                try db.execute(sql: "INSERT INTO local_copies VALUES(?,?,?,?,?,?,?)", arguments: [
                    copy, recording, source, value.copy.relativePath.value, size, digest, value.copy.evidence.rawValue])
                try db.execute(sql: "INSERT INTO registration_operations VALUES(?,?,?,?,?,?)", arguments: [
                    LibraryDatabase.key(value.operationID), LibraryDatabase.key(value.attemptID), recording, source, copy, json])
            }
        }
        // The recording in the middle has lost its file.
        try FileManager.default.removeItem(at: box.file(requests[c8ScaleCount / 2].value.copy))
    }

    @Test func thousandCandidatesReachPrepareSelectionWithinTheDefaultLimit() async throws {
        let box = try C8Sandbox()
        defer { withExtendedLifetime(box) {} }
        try await seed(box)
        #expect(try c4Count(box.root, "SELECT count(*) FROM registration_operations") == 1_000)
        // `seconds` only bounds a hung child. The limit under test is the
        // product's own, which ends a slow inventory with inventoryTimeout.
        let child = try await C8Child.run(.init(action: .scale, root: box.root, batchID: box.batchID, itemIDs: box.itemIDs,
                                                scaleCount: c8ScaleCount, seconds: 180), in: box)
        try #require(child.reason == .exit && child.status == 0)
        let result = try JSONDecoder().decode(C8ScaleReply.self, from: Data(contentsOf: box.reply))
        #expect(result.windowSize == 5 && result.limitSeconds == 10)
        #expect(result.selections.map(\.index) == [0, 500, 999])
        #expect(result.selections.map(\.state) == ["verified", "missing", "verified"])
        #expect(result.selections.map(\.downloadRequired) == [false, true, false])
        #expect(result.selections.allSatisfy { $0.inventorySeconds < result.limitSeconds })
        let inventory = result.selections.map { String(format: "%.3f", $0.inventorySeconds) }.joined(separator: ",")
        let prepare = result.selections.map { String(format: "%.3f", $0.prepareSeconds) }.joined(separator: ",")
        let list = String(format: "%.3f", result.listSeconds)
        print("TASK43_MEASURED candidates=\(c8ScaleCount) window=\(result.windowSize) limit=\(result.limitSeconds) list=\(list)",
              "inventory=\(inventory) prepare=\(prepare) peakBytesBefore=\(result.peakBytesBefore) peakBytesAfter=\(result.peakBytesAfter)")
    }

    @Test func cancellingInsideTheLibraryCheckGivesNoSelectionAndTheLibraryStaysUsable() async throws {
        let box = try C8Sandbox(), cancel = C8CancelOnce()
        defer { withExtendedLifetime(box) {} }
        try await seed(box)
        let hooks = LibraryIdentityTestHooks(inspection: { _ in cancel.fire() })
        let library = try await KoeLibrary.open(.openExisting(box.root), identityTesting: hooks)
        let card = try await C8Card.make(inventory: LibraryCandidateInventory(library: library), entries: try c8ScaleEntries(c8ScaleCount))
        let start = AsyncStream<Void>.makeStream()
        // A plain Task would leave this suite's own threads for the shared pool.
        let task = Task(executorPreference: TestThreadExecutor.shared) { () async throws -> ListingSelection in
            for await _ in start.stream { break }
            return try await card.select(999)
        }
        cancel.arm { task.cancel() }
        start.continuation.yield(()); start.continuation.finish()
        await #expect(throws: ListingFailure.invalidated) { _ = try await task.value }
        #expect(cancel.didFire())
        // Cancellation is not an answer: the user has to read the list again.
        await #expect(throws: ListingFailure.self) { _ = try await card.select(999) }
        #expect(try await card.listing.refresh().isDownloadReady)
        let value = try await card.select(999)
        #expect(c8CandidateState(value) == .verified && !value.downloadRequired)
        #expect(try await library.recordings().count == 1_000)
        await library.close()
    }
}
#endif
