#if os(macOS)
import Foundation
import Dispatch
import Darwin
import CryptoKit
import Testing
import GRDB
import KoeProtocol
import KoeSession
import KoeDownload
@testable import KoeStore

private enum C3OwnedSetup: Error { case helperNotBuilt, childDeadline, noFinalReport }
private struct C3OwnedAudit: Equatable, Sendable {
    let counts: [Int]
    let requests: [Data]
}
private func c3OwnedAudit(_ library: KoeLibrary) async throws -> C3OwnedAudit {
    try await library.withValidatedDatabase { database in
        try database.validatedRead { db in
            let counts = try ["logical_recordings", "recording_sources", "local_copies", "registration_operations"].map {
                try Int.fetchOne(db, sql: "SELECT count(*) FROM " + $0) ?? 0
            }
            return C3OwnedAudit(counts: counts, requests: try Data.fetchAll(db, sql: "SELECT request_json FROM registration_operations ORDER BY rowid"))
        }
    }
}
private func c3OwnedSeed(_ fixture: C1Fixture, library: KoeLibrary) async throws {
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
}
private struct C3OwnedChildRequest: Encodable {
    let action = "query"
    let root: ManagedLibraryRoot
    let recordingID: RecordingID
    let operationID: OperationID
}
private struct C3OwnedChildReply: Decodable {
    let status: String
    let issue: StoreIssue?
    let record: RegisteredRecording?
}
private func c3OwnedReader(_ fixture: C1Fixture, id: RecordingID, operationID: OperationID? = nil) throws -> C3OwnedChildReply {
    guard FileManager.default.isExecutableFile(atPath: fixture.executable.path) else { throw C3OwnedSetup.helperNotBuilt }
    let request = fixture.sandbox.appendingPathComponent(UUID().uuidString + ".c3-query.json")
    let response = fixture.sandbox.appendingPathComponent(UUID().uuidString + ".c3-reply.json")
    try JSONEncoder().encode(C3OwnedChildRequest(root: fixture.root, recordingID: id, operationID: operationID ?? fixture.registration.operationID)).write(to: request, options: .withoutOverwriting)
    let child = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
    child.executableURL = fixture.executable
    child.arguments = ["--store-test-v1", fixture.sandbox.path, request.path, response.path]
    child.standardOutput = output; child.standardError = errors
    child.terminationHandler = { _ in ended.signal() }
    try child.run()
    try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
    guard ended.wait(timeout: .now() + 5) == .success else {
        if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
        throw C3OwnedSetup.childDeadline
    }
    _ = output.fileHandleForReading.readDataToEndOfFile()
    _ = errors.fileHandleForReading.readDataToEndOfFile()
    #expect(child.terminationReason == .exit && child.terminationStatus == 0)
    let reply = try JSONDecoder().decode(C3OwnedChildReply.self, from: Data(contentsOf: response))
    #expect(reply.status == "found" && reply.issue == nil)
    return reply
}
private struct C3OwnedContext: Sendable {
    let entry: RecordingEntry
    let library: KoeLibrary
    let traffic: PR46Traffic
    let sessions: PR46Sessions
    let listing: RecordingListing
}
private func c3OwnedContext(_ library: KoeLibrary, source: RecordingSource, supplied: [CandidateCopy]? = nil) async throws -> C3OwnedContext {
    let entry = RecordingEntry(index: "1", originalName: source.originalName, recordedTime: source.recordedTime, byteCount: source.byteCount)
    let traffic = PR46Traffic()
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial(source.verifiedSerial), firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let sessions = PR46Sessions(session, traffic: traffic)
    let inventory: any CandidateInventory
    if let supplied { inventory = SuppliedCandidateInventory(supplied) }
    else { inventory = LibraryCandidateInventory(library: library) }
    let listing = RecordingListing(sessions: sessions, adapter: PR46ListWire(entries: [entry], traffic: traffic), inventory: inventory)
    #expect(try await listing.refresh().isDownloadReady)
    return C3OwnedContext(entry: entry, library: library, traffic: traffic, sessions: sessions, listing: listing)
}
private struct C3OwnedSelection: Sendable {
    let value: ListingSelection?
    let failure: ListingFailure?
}
private func c3OwnedPrepare(_ context: C3OwnedContext, force: Bool) async throws -> C3OwnedSelection {
    do { return C3OwnedSelection(value: try await context.listing.prepareSelection(context.entry, forceDownload: force), failure: nil) }
    catch let failure as ListingFailure { return C3OwnedSelection(value: nil, failure: failure) }
}
private func c3OwnedRequest(_ selection: ListingSelection) -> DownloadRequest {
    DownloadRequest(session: selection.session, entry: selection.entry, candidate: selection.candidate, forceDownload: selection.forceDownload)
}
private func c3OwnedDownload(_ context: C3OwnedContext, selection: ListingSelection, bytes: Data) async throws -> DownloadReport {
    let policy = DownloadRegistrationPolicy(library: context.library, selection: selection, sessions: context.sessions, lists: context.listing)
    let source = PR46Source(bytes: bytes, traffic: context.traffic)
    let managedRoot = await context.library.root
    let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: managedRoot).audioDirectory), managedPolicy: policy)
    do {
        let item = try await queue.enqueue(c3OwnedRequest(selection)), events = await queue.events(for: item)
        try await queue.start()
        let report = try await pr46Report(events)
        #expect(await source.attempts().count == 1)
        #expect(report.registration?.permitsContinuation == true)
        if case .saved(let copy) = report.download { #expect(try Data(contentsOf: copy.location) == bytes) }
        else { Issue.record("C3 complete synthetic transfer did not produce a saved copy") }
        await queue.shutdown()
        return report
    } catch { await queue.shutdown(); throw error }
}
private func c3OwnedVariant(_ bytes: Data) throws -> Data {
    // Change synthetic payload, then use the existing checksum/strict validator.
    // No second Ogg parser or hash-derived identity is introduced.
    var page = Array(bytes)
    page[page.count - 1] ^= 1
    for i in 22..<26 { page[i] = 0 }
    let crc = DownloadOgg.pageChecksum(page)
    for i in 0..<4 { page[22 + i] = UInt8(truncatingIfNeeded: crc >> (8 * i)) }
    let value = Data(page); try DownloadOgg.validate(value)
    #expect(value.count == bytes.count && value != bytes)
    return value
}
private struct C3OwnedAfterReceiptFailure: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: permit) }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        _ = try await base.prepare(c, permit: permit, material: material)
        throw StoreIssue.storageUnavailable
    }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: permit, plan: plan) }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: permit, plan: plan, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: permit, plan: plan) }
}

@Suite struct C3TitleMutationTests {
    @Test func titleUpdateAndClearChangeOnlyTheFieldAndSurviveIndependentReopen() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let old = try #require(try await library.recording(fixture.registration.recordingID))
        let audit = try await c3OwnedAudit(library)
        let writer: any LibraryTitleUpdating = library
        let renamed = try await writer.setTitle("synthetic-user-title", for: old.registration.recordingID)
        #expect(renamed.registration.title == "synthetic-user-title")
        #expect(renamed.registration.source == old.registration.source && renamed.registration.copy == old.registration.copy)
        #expect(renamed.registration.operationID == old.registration.operationID && renamed.registration.attemptID == old.registration.attemptID)
        #expect(try await c3OwnedAudit(library) == audit)
        #expect(try await writer.setTitle(nil, for: old.registration.recordingID).registration.title == nil)
        #expect(try await c3OwnedAudit(library) == audit)
        _ = try await writer.setTitle("synthetic-final-title", for: old.registration.recordingID)
        await library.close()
        let reply = try c3OwnedReader(fixture, id: old.registration.recordingID)
        #expect(reply.record?.registration.title == "synthetic-final-title")
        #expect(reply.record?.registration.recordingID == old.registration.recordingID)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(old.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func unknownAndClosedTitleUpdatesDoNotCreateRows() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let before = try await c3OwnedAudit(library)
        await #expect(throws: StoreIssue.notFound) { try await library.setTitle("synthetic", for: RecordingID()) }
        #expect(try await c3OwnedAudit(library) == before)
        await library.close()
        await #expect(throws: StoreIssue.closed) { try await library.setTitle("synthetic", for: RecordingID()) }
    }

    @Test func titleChangedAfterDurableC2ReceiptIsNotOverwrittenByCommit() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let entry = RecordingEntry(index: "1", originalName: fixture.registration.source.originalName, recordedTime: fixture.registration.source.recordedTime, byteCount: fixture.registration.source.byteCount)
        let copy = CandidateCopy(sourceIdentity: .verifiedSerial(fixture.registration.source.verifiedSerial), location: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), entry: entry, state: .verified, contentDigest: fixture.registration.copy.sha256)
        // Explicit supplied P1 control isolates title/commit interleaving. The
        // separate journey suite below always uses the real persistent inventory.
        let context = try await c3OwnedContext(library, source: fixture.registration.source, supplied: [copy])
        let selected = try #require(try await c3OwnedPrepare(context, force: true).value)
        let policy = DownloadRegistrationPolicy(library: library, selection: selected, sessions: context.sessions, lists: context.listing)
        let gate = PR46Gate(), source = PR46Source(bytes: fixture.bytes, traffic: context.traffic)
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in if phase == .prepared { await gate.hold() } })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe, managedPolicy: policy)
        do {
            let item = try await queue.enqueue(c3OwnedRequest(selected)), events = await queue.events(for: item)
            try await queue.start(); try await pr46Bounded { await gate.ready() }
            let attempt = try #require(await source.attempts().first)
            let receipt = try #require(await policy.observation(for: attempt)?.receipt)
            #expect(try await DownloadRegistrationHandoff(library: library).resolution(for: receipt.intent.operationID)?.state == .receiptDurable)
            _ = try await library.setTitle("synthetic-title-during-commit", for: fixture.registration.recordingID)
            gate.open()
            let report = try await pr46Report(events)
            #expect(report.registration?.permitsContinuation == true)
            #expect(try await library.recording(fixture.registration.recordingID)?.registration.title == "synthetic-title-during-commit")
            #expect(try await c3OwnedAudit(library).counts == [1, 1, 1, 2])
            await queue.shutdown(); await library.close()
            #expect(try c3OwnedReader(fixture, id: fixture.registration.recordingID, operationID: receipt.intent.operationID).record?.registration.title == "synthetic-title-during-commit")
        } catch { gate.open(); await queue.shutdown(); await library.close(); throw error }
    }
}

@Suite struct C3OwnedJourneyTests {
    @Test func healthyPersistentTargetSupportsOrdinaryAndForcedSelection() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let context = try await c3OwnedContext(library, source: fixture.registration.source)
        let ordinary = try await c3OwnedPrepare(context, force: false)
        #expect(ordinary.failure == nil)
        if let selection = ordinary.value {
            #expect(!selection.downloadRequired)
            if case .candidate(let copy) = selection.candidate { #expect(copy.state == .verified && copy.contentDigest == fixture.registration.copy.sha256) }
            else { Issue.record("A strictly validated stored target must not become none") }
            let forced = try await c3OwnedPrepare(context, force: true)
            #expect(forced.failure == nil && forced.value?.downloadRequired == true)
        }
        await library.close()
    }

    @Test func forcedSameContentKeepsIdentityTitleAndOneFormalFileAfterChildReopen() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        _ = try await library.setTitle("synthetic-kept-title", for: fixture.registration.recordingID)
        let context = try await c3OwnedContext(library, source: fixture.registration.source)
        let prepared = try await c3OwnedPrepare(context, force: true)
        #expect(prepared.failure == nil)
        guard let selection = prepared.value else { await library.close(); return }
        let report = try await c3OwnedDownload(context, selection: selection, bytes: fixture.bytes)
        #expect(report.registration?.recordingID == fixture.registration.recordingID.rawValue)
        #expect(try await c3OwnedAudit(library).counts == [1, 1, 1, 2])
        let names = try FileManager.default.contentsOfDirectory(atPath: LibraryLayout(root: fixture.root).audioDirectory.path)
        #expect(names.filter { $0.hasSuffix(".ogg") }.count == 1)
        await library.close()
        let reply = try c3OwnedReader(fixture, id: fixture.registration.recordingID, operationID: OperationID(try #require(report.registration?.operationID)))
        #expect(reply.record?.registration.title == "synthetic-kept-title")
        #expect(reply.record?.registration.copy.id == fixture.registration.copy.id)
    }

    @Test(arguments: [false, true])
    func confirmedMissingOrDamagedCopyGetsReplacementWithOriginalIdentity(_ damaged: Bool) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        _ = try await library.setTitle("synthetic-title-before-external-change", for: fixture.registration.recordingID)
        let old = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        if damaged { try Data(repeating: 0, count: fixture.bytes.count).write(to: old) }
        else { try FileManager.default.moveItem(at: old, to: fixture.sandbox.appendingPathComponent("moved-synthetic.ogg")) }
        let context = try await c3OwnedContext(library, source: fixture.registration.source)
        let prepared = try await c3OwnedPrepare(context, force: false)
        #expect(prepared.failure == nil)
        guard let selection = prepared.value else { await library.close(); return }
        #expect(selection.downloadRequired)
        if case .candidate(let copy) = selection.candidate { #expect(copy.state == (damaged ? .damaged : .missing)) }
        else { Issue.record("Confirmed unusable history cannot be omitted as none") }
        let report = try await c3OwnedDownload(context, selection: selection, bytes: fixture.bytes)
        #expect(report.registration?.recordingID == fixture.registration.recordingID.rawValue)
        #expect(try await c3OwnedAudit(library).counts == [1, 1, 2, 2]) // old copy remains audit history
        let next = try await c3OwnedContext(library, source: fixture.registration.source)
        let projected = try await c3OwnedPrepare(next, force: false)
        #expect(projected.failure == nil && projected.value?.downloadRequired == false)
        if let selected = projected.value, case .candidate(let copy) = selected.candidate { #expect(copy.state == .verified) }
        else { Issue.record("Replaced bad history must not remain an ambiguous active candidate") }
        await library.close()
        let reply = try c3OwnedReader(fixture, id: fixture.registration.recordingID, operationID: OperationID(try #require(report.registration?.operationID)))
        #expect(reply.record?.registration.title == "synthetic-title-before-external-change")
        #expect(reply.record?.registration.copy.id != fixture.registration.copy.id)
        let path = try #require(reply.record?.registration.copy.relativePath.value)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(path)) == fixture.bytes)
    }

    @Test func otherVerifiedSourceWithSameBytesCreatesAnIndependentRecording() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let old = fixture.registration.source
        let source = RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-C3-OTHER", originalName: old.originalName, recordedTime: old.recordedTime, byteCount: old.byteCount)
        let context = try await c3OwnedContext(library, source: source)
        let prepared = try await c3OwnedPrepare(context, force: false)
        #expect(prepared.failure == nil && prepared.value?.candidate == CandidateMatch.none)
        guard let selection = prepared.value else { await library.close(); return }
        let report = try await c3OwnedDownload(context, selection: selection, bytes: fixture.bytes)
        #expect(report.registration?.recordingID != fixture.registration.recordingID.rawValue)
        #expect(try await c3OwnedAudit(library).counts == [2, 2, 2, 2])
        #expect(try await library.recording(fixture.registration.recordingID)?.registration.title == fixture.registration.title)
        let newID = try #require(report.registration?.recordingID)
        await library.close()
        #expect(try c3OwnedReader(fixture, id: RecordingID(newID), operationID: OperationID(try #require(report.registration?.operationID))).record?.registration.source.verifiedSerial == source.verifiedSerial)
    }

    @Test func sameMetadataDifferentContentIsPreservedAsAnotherRecording() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let bytes = try c3OwnedVariant(fixture.bytes)
        let context = try await c3OwnedContext(library, source: fixture.registration.source)
        let prepared = try await c3OwnedPrepare(context, force: true)
        #expect(prepared.failure == nil)
        guard let selection = prepared.value else { await library.close(); return }
        let report = try await c3OwnedDownload(context, selection: selection, bytes: bytes)
        #expect(report.registration?.recordingID != fixture.registration.recordingID.rawValue)
        #expect(try await c3OwnedAudit(library).counts == [2, 2, 2, 2])
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        await library.close()
    }

    @Test func multipleValidContentVersionsRequireExplicitChoice() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let bytes = try c3OwnedVariant(fixture.bytes), id = CopyID()
        let copy = LibraryCopy(id: id, relativePath: try ManagedRelativePath("audio/" + id.rawValue.uuidString.lowercased() + ".ogg"), byteCount: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), evidence: .p1StrictOgg)
        try bytes.write(to: fixture.root.location.appendingPathComponent(copy.relativePath.value), options: .withoutOverwriting)
        let old = fixture.registration.source
        let source = RecordingSource(id: SourceID(), verifiedSerial: old.verifiedSerial, originalName: old.originalName, recordedTime: old.recordedTime, byteCount: old.byteCount)
        _ = try await library.registerCompleteCopy(.init(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(), source: source, copy: copy, title: "synthetic-second-version"))
        let before = try await c3OwnedAudit(library)
        let context = try await c3OwnedContext(library, source: old)
        let prepared = try await c3OwnedPrepare(context, force: false)
        #expect(prepared.value == nil && prepared.failure == .ambiguousCandidate)
        #expect(try await c3OwnedAudit(library) == before)
        await library.close()
    }

    @Test func uncertainLinkedReplacementStopsInsteadOfBecomingNone() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await c3OwnedSeed(fixture, library: library)
        let old = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        let moved = fixture.sandbox.appendingPathComponent("kept-synthetic-original.ogg")
        try FileManager.default.moveItem(at: old, to: moved)
        try FileManager.default.createSymbolicLink(at: old, withDestinationURL: moved)
        let before = try await c3OwnedAudit(library)
        let context = try await c3OwnedContext(library, source: fixture.registration.source)
        let prepared = try await c3OwnedPrepare(context, force: true)
        #expect(prepared.value == nil && prepared.failure == .inventoryFailure)
        let traffic = await context.traffic.snapshot()
        #expect(traffic.total["source.begin", default: 0] == 0)
        #expect(try await c3OwnedAudit(library) == before)
        #expect(try Data(contentsOf: moved) == fixture.bytes)
        await library.close()
    }

    @Test func completeUnpublishedC2PartRemainsPendingReviewWithoutAnotherSend() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let context = try await c3OwnedContext(library, source: fixture.registration.source)
        let selected = try #require(try await c3OwnedPrepare(context, force: false).value)
        let base = DownloadRegistrationPolicy(library: library, selection: selected, sessions: context.sessions, lists: context.listing)
        let source = PR46Source(bytes: fixture.bytes, traffic: context.traffic)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: C3OwnedAfterReceiptFailure(base: base))
        do {
            let item = try await queue.enqueue(c3OwnedRequest(selected)), events = await queue.events(for: item)
            try await queue.start(); _ = try await pr46Report(events)
            let attempt = try #require(await source.attempts().first), receipt = try #require(await base.observation(for: attempt)?.receipt)
            let part = fixture.root.location.appendingPathComponent(receipt.part.value)
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(!FileManager.default.fileExists(atPath: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
            #expect(try await library.registration(for: receipt.intent.operationID) == nil)
            let handoff = DownloadRegistrationHandoff(library: library)
            #expect(try await handoff.reconcile().first { $0.operationID == receipt.intent.operationID }?.state == .pendingReview)
            #expect(await source.attempts().count == 1)
            #expect(try Data(contentsOf: part) == fixture.bytes)
            await queue.shutdown(); await library.close()
        } catch { await queue.shutdown(); await library.close(); throw error }
    }
}
#endif
