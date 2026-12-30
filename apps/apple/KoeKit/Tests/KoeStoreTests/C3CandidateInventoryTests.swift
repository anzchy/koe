#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
@testable import KoeStore

private enum C3FixtureIssue: Error { case helperNotBuilt, helperDeadline }
private actor C3Sessions: SessionProviding {
    let value: SessionContext
    init(_ value: SessionContext) { self.value = value }
    func currentSession() -> SessionContext { value }
    func verify(_ expected: SessionContext) throws {
        guard expected == value else { throw SessionFailure.staleSession }
    }
}
private actor C3List: ListingAdapter {
    let entry: RecordingEntry
    private var counts = 0
    private var windows = 0
    init(_ entry: RecordingEntry) { self.entry = entry }
    func independentCount(_ request: ListingRequest) -> ListingCountReply {
        counts += 1
        return ListingCountReply(request: request, count: 1)
    }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        windows += 1
        let body = Data("1,\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);".utf8)
        return ListingWindowReply(request: request, notifications: [try Frame(command: 0x0043, body: body).encoded()])
    }
    func observations() -> (Int, Int) { (counts, windows) }
}
private func c3Entry(_ source: RecordingSource, name: String? = nil) -> RecordingEntry {
    RecordingEntry(index: "1", originalName: name ?? source.originalName,
                   recordedTime: source.recordedTime, byteCount: source.byteCount)
}
private func c3Session(_ serial: String) -> SessionContext {
    SessionContext(generation: UUID(), identity: .verifiedSerial(serial),
                   firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
}
private func c3Register(_ fixture: C1Fixture, in library: KoeLibrary) async throws {
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value),
                            options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
}
private struct C3SelectionResult: Sendable {
    let selection: ListingSelection?
    let failure: ListingFailure?
}
// Known policy failures are observed as behavior. Unexpected errors propagate as
// errors and cannot masquerade as a RED assertion about the intended contract.
private func c3Prepare(_ listing: RecordingListing, entry: RecordingEntry) async throws -> C3SelectionResult {
    do { return C3SelectionResult(selection: try await listing.prepareSelection(entry), failure: nil) }
    catch let failure as ListingFailure { return C3SelectionResult(selection: nil, failure: failure) }
}
private struct C3ReaderRequest: Encodable {
    let action = "query"
    let root: ManagedLibraryRoot
    let registration: CompleteCopyRegistration
    let recordingID: RecordingID
    let operationID: OperationID
}
private struct C3ReaderReply: Decodable {
    let status: String
    let issue: StoreIssue?
    let record: RegisteredRecording?
}
private func c3ReadInIndependentProcess(_ fixture: C1Fixture) throws -> (Int32, C3ReaderReply) {
    guard FileManager.default.isExecutableFile(atPath: fixture.executable.path) else { throw C3FixtureIssue.helperNotBuilt }
    let input = fixture.sandbox.appendingPathComponent("c3-query.json")
    let output = fixture.sandbox.appendingPathComponent("c3-reply.json")
    let request = C3ReaderRequest(root: fixture.root, registration: fixture.registration,
                                 recordingID: fixture.registration.recordingID, operationID: fixture.registration.operationID)
    try JSONEncoder().encode(request).write(to: input, options: .withoutOverwriting)
    let child = Process(), out = Pipe(), errors = Pipe(), done = DispatchSemaphore(value: 0)
    child.executableURL = fixture.executable
    child.arguments = ["--store-test-v1", fixture.sandbox.path, input.path, output.path]
    child.standardOutput = out; child.standardError = errors
    child.terminationHandler = { _ in done.signal() }
    try child.run()
    try out.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
    guard done.wait(timeout: .now() + 5) == .success else {
        if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
        throw C3FixtureIssue.helperDeadline
    }
    // The fixed helper emits bounded diagnostics. Do not print raw output/path.
    _ = out.fileHandleForReading.readDataToEndOfFile()
    _ = errors.fileHandleForReading.readDataToEndOfFile()
    return (child.terminationStatus, try JSONDecoder().decode(C3ReaderReply.self, from: Data(contentsOf: output)))
}

@Suite struct C3CandidateInventoryTests {
    @Test func emptyPersistentTargetMayProceedThroughPrepareSelection() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let entry = c3Entry(fixture.registration.source), session = c3Session(fixture.registration.source.verifiedSerial)
        let inventory = LibraryCandidateInventory(library: library)
        // The real target query is empty. The production listing must call it,
        // rather than the unsupported whole-inventory API.
        #expect(try await inventory.copies(for: entry, source: session.identity).isEmpty)
        let list = C3List(entry)
        let listing = RecordingListing(sessions: C3Sessions(session), adapter: list, inventory: inventory)
        #expect(try await listing.refresh().isDownloadReady)
        let observed = try await c3Prepare(listing, entry: entry)
        #expect(observed.failure == nil)
        #expect(observed.selection?.candidate == CandidateMatch.none)
        #expect(observed.selection?.downloadRequired == true)
        let reads = await list.observations()
        #expect(reads.0 >= 4 && reads.1 >= 2)
        await library.close()
    }

    @Test func unrelatedStoredCopyDoesNotBlockANewTarget() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3Register(fixture, in: library)
        let entry = c3Entry(fixture.registration.source, name: "synthetic-other-entry")
        let session = c3Session(fixture.registration.source.verifiedSerial)
        let target = try LibraryCandidateTarget(source: session.identity, entry: entry)
        #expect(try await library.candidateSnapshot(for: target).candidates.isEmpty)
        #expect(try await library.candidates(matching: fixture.registration.source).count == 1)
        let listing = RecordingListing(sessions: C3Sessions(session), adapter: C3List(entry),
                                       inventory: LibraryCandidateInventory(library: library))
        #expect(try await listing.refresh().isDownloadReady)
        let observed = try await c3Prepare(listing, entry: entry)
        #expect(observed.failure == nil)
        #expect(observed.selection?.candidate == CandidateMatch.none)
        #expect(observed.selection?.downloadRequired == true)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        await library.close()
    }

    @Test func selectedStoredCopyStopsForRevalidationInsteadOfBecomingNone() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3Register(fixture, in: library)
        let entry = c3Entry(fixture.registration.source), session = c3Session(fixture.registration.source.verifiedSerial)
        let target = try LibraryCandidateTarget(source: session.identity, entry: entry)
        let snapshot = try await library.candidateSnapshot(for: target)
        #expect(snapshot.requiresLocalRevalidation)
        #expect(snapshot.candidates.count == 1)
        #expect(snapshot.candidates.first?.health == .pendingReview)
        #expect(snapshot.candidates.first?.recordingID == fixture.registration.recordingID)
        let inventory = LibraryCandidateInventory(library: library)
        // Historical method name kept for the selector. The phase-only stop is
        // now replaced by a fresh real strict-verification witness, never none.
        let verifier: any LibraryCandidateRevalidating = library
        let checked = try await verifier.revalidateCandidates(matching: target)
        #expect(!checked.requiresLocalRevalidation && checked.candidates.count == 1)
        #expect(checked.candidates.first?.health == .verified)
        #expect(checked.candidates.first?.recordingID == fixture.registration.recordingID)
        let copies = try await inventory.copies(for: entry, source: session.identity)
        #expect(copies.count == 1 && copies.first?.state == .verified)
        #expect(copies.first?.contentDigest == fixture.registration.copy.sha256)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        let listing = RecordingListing(sessions: C3Sessions(session), adapter: C3List(entry), inventory: inventory)
        #expect(try await listing.refresh().isDownloadReady)
        let observed = try await c3Prepare(listing, entry: entry)
        #expect(observed.failure == nil && observed.selection?.downloadRequired == false)
        if let selection = observed.selection, case .candidate(let copy) = selection.candidate { #expect(copy.state == .verified) }
        else { Issue.record("A revalidated stored target must not be omitted as none") }
        #expect(try await library.recording(fixture.registration.recordingID)?.registration.title == fixture.registration.title)
        await library.close()
    }

    @Test func weakIdentityIsRejectedBeforeItCanQueryCandidates() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let inventory = LibraryCandidateInventory(library: library)
        let entry = c3Entry(fixture.registration.source)
        await #expect(throws: LibraryCandidateIssue.unverifiedSource) {
            try await inventory.copies(for: entry, source: .weakAdvertisement(manufacturerPrefix: Data([0]), name: "synthetic-weak"))
        }
        #expect(try await library.candidates(matching: fixture.registration.source).isEmpty)
        await library.close()
    }

    @Test func cancelledTargetLookupIsNotAnEmptySuccess() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let inventory = LibraryCandidateInventory(library: library)
        let entry = c3Entry(fixture.registration.source), source = c3Session(fixture.registration.source.verifiedSerial).identity
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate.stream { break }
            return try await inventory.copies(for: entry, source: source)
        }
        task.cancel(); gate.continuation.yield(()); gate.continuation.finish()
        var cancellationObserved = false
        do { _ = try await task.value }
        catch is CancellationError { cancellationObserved = true }
        #expect(cancellationObserved)
        await library.close()
    }

    @Test func suppliedVerifiedInventoryRetainsTheExistingP1Positive() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3Register(fixture, in: library)
        let entry = c3Entry(fixture.registration.source), session = c3Session(fixture.registration.source.verifiedSerial)
        let copy = CandidateCopy(sourceIdentity: session.identity,
            location: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value),
            entry: entry, state: .verified, contentDigest: fixture.registration.copy.sha256)
        let listing = RecordingListing(sessions: C3Sessions(session), adapter: C3List(entry), inventory: SuppliedCandidateInventory([copy]))
        #expect(try await listing.refresh().isDownloadReady)
        let selection = try await listing.prepareSelection(entry)
        #expect(selection.candidate == .candidate(copy) && !selection.downloadRequired)
        let forced = try await listing.prepareSelection(entry, forceDownload: true)
        #expect(forced.downloadRequired && forced.preserveExistingUserEdits)
        await library.close()
    }

    @Test func independentReaderFindsPersistedIDsTitleAndDigest() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3Register(fixture, in: library)
        let first = try #require(try await library.recording(fixture.registration.recordingID))
        await library.close()
        let (exit, reply) = try c3ReadInIndependentProcess(fixture)
        #expect(exit == 0 && reply.status == "found" && reply.issue == nil)
        #expect(reply.record == first)
        #expect(reply.record?.registration.recordingID == fixture.registration.recordingID)
        #expect(reply.record?.registration.title == fixture.registration.title)
        #expect(reply.record?.registration.copy.sha256 == fixture.registration.copy.sha256)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func anotherVerifiedSourceDoesNotBorrowTheStoredIdentity() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3Register(fixture, in: library)
        let entry = c3Entry(fixture.registration.source), source = IdentityEvidence.verifiedSerial("SYNTHETIC-C3-OTHER")
        let target = try LibraryCandidateTarget(source: source, entry: entry)
        #expect(try await library.candidateSnapshot(for: target).candidates.isEmpty)
        #expect(try await LibraryCandidateInventory(library: library).copies(for: entry, source: source).isEmpty)
        let original = try await library.candidates(matching: fixture.registration.source)
        #expect(original.count == 1 && original.first?.recordingID == fixture.registration.recordingID)
        await library.close()
    }
}
#endif
