#if os(macOS)
import Foundation
import Darwin
import Testing
import GRDB
import KoeProtocol
import KoeSession
import KoeDownload
@testable import KoeStore

private enum C3RevalidationProbeError: Error { case temporarilyUnavailable, missingReport }
private final class C3RevalidationTrace: @unchecked Sendable {
    enum Mode: Equatable { case count, unavailable, drift, cancel }
    private let lock = NSLock()
    private var mode: Mode = .count, active = false, visits = 0
    private var location: URL?, moved: URL?, bytes: Data?
    private var cancellation: (@Sendable () -> Void)?
    func arm(_ mode: Mode, location: URL? = nil, moved: URL? = nil, bytes: Data? = nil, cancellation: (@Sendable () -> Void)? = nil) {
        lock.lock(); defer { lock.unlock() }
        self.mode = mode; self.location = location; self.moved = moved
        self.bytes = bytes; self.cancellation = cancellation; active = true; visits = 0
    }
    func disarm() { lock.lock(); active = false; cancellation = nil; lock.unlock() }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return visits }
    func inspect(_ releaseLockAvailable: Bool) throws {
        lock.lock()
        guard active else { lock.unlock(); return }
        visits += 1
        let action = mode, location = self.location, moved = self.moved, bytes = self.bytes, cancellation = self.cancellation
        if action == .drift || action == .cancel { mode = .count }
        lock.unlock()
        #expect(!releaseLockAvailable)
        switch action {
        case .count: break
        case .unavailable: throw C3RevalidationProbeError.temporarilyUnavailable
        case .cancel: cancellation?()
        case .drift:
            let old = try #require(location), held = try #require(moved), content = try #require(bytes)
            try FileManager.default.moveItem(at: old, to: held)
            try content.write(to: old, options: .withoutOverwriting)
        }
    }
}
private func c3RevalidationSeed(_ fixture: C1Fixture, library: KoeLibrary) async throws {
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
}
private func c3RevalidationEntry(_ fixture: C1Fixture) -> RecordingEntry {
    RecordingEntry(index: "1", originalName: fixture.registration.source.originalName,
        recordedTime: fixture.registration.source.recordedTime, byteCount: fixture.registration.source.byteCount)
}
private func c3RevalidationTarget(_ fixture: C1Fixture) throws -> LibraryCandidateTarget {
    try LibraryCandidateTarget(source: .verifiedSerial(fixture.registration.source.verifiedSerial), entry: c3RevalidationEntry(fixture))
}
private func c3RevalidationListing(_ fixture: C1Fixture, library: KoeLibrary, traffic: PR46Traffic) -> (PR46Sessions, RecordingListing) {
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial(fixture.registration.source.verifiedSerial),
        firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let sessions = PR46Sessions(session, traffic: traffic)
    return (sessions, RecordingListing(sessions: sessions,
        adapter: PR46ListWire(entries: [c3RevalidationEntry(fixture)], traffic: traffic), inventory: LibraryCandidateInventory(library: library)))
}
private func c3RevalidationDownload(_ fixture: C1Fixture, library: KoeLibrary) async throws {
    let traffic = PR46Traffic(), (sessions, listing) = c3RevalidationListing(fixture, library: library, traffic: traffic)
    #expect(try await listing.refresh().isDownloadReady)
    let selection = try await listing.prepareSelection(c3RevalidationEntry(fixture))
    #expect(selection.downloadRequired)
    let source = PR46Source(bytes: fixture.bytes, traffic: traffic)
    let policy = DownloadRegistrationPolicy(library: library, selection: selection, sessions: sessions, lists: listing)
    let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: policy)
    do {
        let item = try await queue.enqueue(.init(session: selection.session, entry: selection.entry, candidate: selection.candidate, forceDownload: selection.forceDownload))
        let events = await queue.events(for: item)
        try await queue.start()
        let report = try await pr46Report(events)
        #expect(report.registration?.permitsContinuation == true)
        #expect(report.registration?.recordingID == fixture.registration.recordingID.rawValue)
        #expect(await source.attempts().count == 1)
        if case .saved(let copy) = report.download { #expect(try Data(contentsOf: copy.location) == fixture.bytes) }
        else { Issue.record("C3 replacement must retain a complete saved file") }
        await queue.shutdown()
    } catch { await queue.shutdown(); throw error }
}

@Suite(.storeExecutor) struct C3RevalidationTests {
    @Test(arguments: [false, true])
    func confirmedBadCopiesStayExplicitRatherThanEmpty(_ damaged: Bool) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3RevalidationSeed(fixture, library: library)
        let location = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        if damaged { try Data(repeating: 0, count: fixture.bytes.count).write(to: location) }
        else { try FileManager.default.moveItem(at: location, to: fixture.sandbox.appendingPathComponent("kept-original.ogg")) }
        let snapshot = try await library.revalidateCandidates(matching: c3RevalidationTarget(fixture))
        #expect(snapshot.candidates.count == 1 && !snapshot.requiresLocalRevalidation)
        #expect(snapshot.candidates.first?.health == (damaged ? .damaged : .missing))
        let copies = try await LibraryCandidateInventory(library: library).copies(for: c3RevalidationEntry(fixture), source: .verifiedSerial(fixture.registration.source.verifiedSerial))
        #expect(copies.count == 1 && copies.first?.state == (damaged ? .damaged : .missing))
        #expect(try await library.recording(fixture.registration.recordingID)?.registration.title == fixture.registration.title)
        await library.close()
    }

    @Test func temporarilyUnverifiableIsPendingAndCannotInduceDownload() async throws {
        let fixture = try C1Fixture(), trace = C3RevalidationTrace()
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: LibraryIdentityTestHooks(inspection: { try trace.inspect($0) }))
        try await c3RevalidationSeed(fixture, library: library)
        trace.arm(.unavailable)
        let snapshot = try await library.revalidateCandidates(matching: c3RevalidationTarget(fixture))
        #expect(snapshot.requiresLocalRevalidation && snapshot.candidates.count == 1)
        #expect(snapshot.candidates.first?.health == .needsRevalidation)
        await #expect(throws: LibraryCandidateIssue.needsRevalidation) {
            try await LibraryCandidateInventory(library: library).copies(for: c3RevalidationEntry(fixture), source: .verifiedSerial(fixture.registration.source.verifiedSerial))
        }
        let traffic = PR46Traffic(), (_, listing) = c3RevalidationListing(fixture, library: library, traffic: traffic)
        #expect(try await listing.refresh().isDownloadReady)
        await #expect(throws: ListingFailure.inventoryFailure) { try await listing.prepareSelection(c3RevalidationEntry(fixture), forceDownload: true) }
        #expect(await traffic.snapshot().total["source.begin", default: 0] == 0)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        trace.disarm(); await library.close()
    }

    @Test func sameNameObjectDriftIsNotSilentlyValidated() async throws {
        let fixture = try C1Fixture(), trace = C3RevalidationTrace()
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: LibraryIdentityTestHooks(inspection: { try trace.inspect($0) }))
        try await c3RevalidationSeed(fixture, library: library)
        let location = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        let held = fixture.sandbox.appendingPathComponent("original-object-kept.ogg")
        trace.arm(.drift, location: location, moved: held, bytes: fixture.bytes)
        let snapshot = try await library.revalidateCandidates(matching: c3RevalidationTarget(fixture))
        #expect(snapshot.requiresLocalRevalidation && snapshot.candidates.count == 1)
        #expect(snapshot.candidates.first?.health == .needsRevalidation)
        #expect(try Data(contentsOf: held) == fixture.bytes && Data(contentsOf: location) == fixture.bytes)
        trace.disarm(); await library.close()
    }

    @Test func cancellationDuringSelectedStrictInspectionIsNotEmptySuccess() async throws {
        let fixture = try C1Fixture(), trace = C3RevalidationTrace()
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: LibraryIdentityTestHooks(inspection: { try trace.inspect($0) }))
        try await c3RevalidationSeed(fixture, library: library)
        let target = try c3RevalidationTarget(fixture), gate = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate.stream { break }
            return try await library.revalidateCandidates(matching: target)
        }
        trace.arm(.cancel, cancellation: { task.cancel() })
        gate.continuation.yield(()); gate.continuation.finish()
        var cancelled = false
        do { _ = try await task.value }
        catch is CancellationError { cancelled = true }
        #expect(cancelled && trace.count() > 0)
        trace.disarm()
        #expect(try await library.candidateSnapshot(for: target).candidates.count == 1)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        await library.close()
    }

    @Test func thousandUnrelatedCopiesAreMetadataOnlyAndOnlyTargetIsInspected() async throws {
        let fixture = try C1Fixture(), trace = C3RevalidationTrace()
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: LibraryIdentityTestHooks(inspection: { try trace.inspect($0) }))
        try await c3RevalidationSeed(fixture, library: library)
        for index in 0..<1_000 {
            let id = CopyID()
            let copy = LibraryCopy(id: id, relativePath: try ManagedRelativePath("audio/" + id.rawValue.uuidString.lowercased() + ".ogg"), byteCount: fixture.registration.copy.byteCount, sha256: fixture.registration.copy.sha256, evidence: .p1StrictOgg)
            try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(copy.relativePath.value), options: .withoutOverwriting)
            let source = RecordingSource(id: SourceID(), verifiedSerial: fixture.registration.source.verifiedSerial,
                originalName: "synthetic-unrelated-\(index)", recordedTime: fixture.registration.source.recordedTime, byteCount: copy.byteCount)
            _ = try await library.registerCompleteCopy(.init(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(), source: source, copy: copy))
        }
        trace.arm(.count)
        let target = try c3RevalidationTarget(fixture)
        #expect(try await library.candidateSnapshot(for: target).candidates.count == 1)
        #expect(trace.count() == 0)
        let snapshot = try await library.revalidateCandidates(matching: target)
        #expect(snapshot.candidates.count == 1 && snapshot.candidates.first?.health == .verified)
        #expect((1...4).contains(trace.count())) // bounded selected-file work, not 1001 content scans
        trace.disarm(); await library.close()
    }

    @Test func receiptBackedUnpublishedPartBlocksAnOtherwiseEmptyTarget() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), draft = try c2Receipt(fixture, intent: intent)
        let part = fixture.root.location.appendingPathComponent(draft.part.value)
        try fixture.bytes.write(to: part, options: .withoutOverwriting)
        var object = stat()
        #expect(lstat(part.path, &object) == 0)
        let receipt = try c2Receipt(fixture, intent: intent, object: .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)))
        let handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent); try await handoff.persistValidatedReceipt(receipt)
        let snapshot = try await library.revalidateCandidates(matching: c3RevalidationTarget(fixture))
        #expect(snapshot.candidates.isEmpty && snapshot.hasUnsettledDownload && snapshot.requiresLocalRevalidation)
        await #expect(throws: LibraryCandidateIssue.needsRevalidation) {
            try await LibraryCandidateInventory(library: library).copies(for: c3RevalidationEntry(fixture), source: .verifiedSerial(fixture.registration.source.verifiedSerial))
        }
        var unrelated = c3RevalidationEntry(fixture)
        unrelated = RecordingEntry(index: "1", originalName: "synthetic-unrelated-pending-target", recordedTime: unrelated.recordedTime, byteCount: unrelated.byteCount)
        #expect(try await LibraryCandidateInventory(library: library).copies(for: unrelated, source: .verifiedSerial(fixture.registration.source.verifiedSerial)).isEmpty)
        #expect(try Data(contentsOf: part) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        #expect(try await handoff.resolution(for: intent.operationID)?.state == .receiptDurable)
        #expect(try await library.recording(intent.recordingID) == nil)
        await library.close()
    }

    @Test func sameIdentityAndHashWithoutCommittedReplacementDoesNotRetireHistory() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3RevalidationSeed(fixture, library: library)
        let old = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try FileManager.default.moveItem(at: old, to: fixture.sandbox.appendingPathComponent("old-kept.ogg"))
        let id = CopyID(), previous = fixture.registration.copy
        let copy = LibraryCopy(id: id, relativePath: try ManagedRelativePath("audio/" + id.rawValue.uuidString.lowercased() + ".ogg"), byteCount: previous.byteCount, sha256: previous.sha256, evidence: previous.evidence)
        try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(copy.relativePath.value), options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(.init(operationID: OperationID(), attemptID: AttemptID(), recordingID: fixture.registration.recordingID, source: fixture.registration.source, copy: copy))
        let snapshot = try await library.revalidateCandidates(matching: c3RevalidationTarget(fixture))
        #expect(snapshot.candidates.count == 2)
        #expect(snapshot.candidates.filter { $0.health == .missing }.count == 1)
        #expect(snapshot.candidates.filter { $0.health == .verified }.count == 1)
        #expect(try await library.candidates(matching: fixture.registration.source).count == 2)
        await library.close()
    }

    @Test func chainedCommittedReplacementsRetireBadAncestorsButKeepAudit() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3RevalidationSeed(fixture, library: library)
        _ = try await library.setTitle("synthetic-chain-title", for: fixture.registration.recordingID)
        for step in 0..<2 {
            let current = try #require(try await library.recording(fixture.registration.recordingID))
            let location = fixture.root.location.appendingPathComponent(current.registration.copy.relativePath.value)
            try FileManager.default.moveItem(at: location, to: fixture.sandbox.appendingPathComponent("chain-old-\(step).ogg"))
            try await c3RevalidationDownload(fixture, library: library)
        }
        let target = try c3RevalidationTarget(fixture)
        #expect(try await library.candidateSnapshot(for: target).candidates.count == 3)
        let effective = try await library.revalidateCandidates(matching: target)
        #expect(effective.candidates.count == 1 && effective.candidates.first?.health == .verified)
        #expect(effective.candidates.first?.recordingID == fixture.registration.recordingID)
        #expect(try await library.recording(fixture.registration.recordingID)?.registration.title == "synthetic-chain-title")
        #expect(try await library.candidates(matching: fixture.registration.source).count == 3)
        #expect(try Data(contentsOf: fixture.sandbox.appendingPathComponent("chain-old-0.ogg")) == fixture.bytes)
        #expect(try Data(contentsOf: fixture.sandbox.appendingPathComponent("chain-old-1.ogg")) == fixture.bytes)
        await library.close()
    }
}
#endif
