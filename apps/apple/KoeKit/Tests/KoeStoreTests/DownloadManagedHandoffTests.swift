#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeProtocol
import KoeSession
@testable import KoeStore

private struct ManagedTestDeadline: Error {}
private func managedBounded<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask { try await ContinuousClock().sleep(for: .seconds(5)); throw ManagedTestDeadline() }
        defer { group.cancelAll() }; guard let result = try await group.next() else { throw ManagedTestDeadline() }; return result
    }
}
private struct ManagedTestGate: Sendable {
    let arrived = AsyncStream<Void>.makeStream(), released = AsyncStream<Void>.makeStream()
    func hold() async { arrived.continuation.yield(()); for await _ in released.stream { break } }
    func wait() async { for await _ in arrived.stream { break } }
    func open() { released.continuation.yield(()); released.continuation.finish() }
}
private actor ManagedTestSessions: SessionProviding {
    let session: SessionContext
    init(_ value: SessionContext) { session = value }
    func currentSession() -> SessionContext { session }
    func verify(_ value: SessionContext) throws { guard value == session else { throw SessionFailure.staleSession } }
}
private struct ManagedTestList: ListingAdapter {
    let entries: [RecordingEntry]
    func independentCount(_ request: ListingRequest) -> ListingCountReply { .init(request: request, count: entries.count) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        let text: String = request.range.map { index -> String in
            let entry = entries[index - 1]; return "\(index),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }.joined()
        return .init(request: request, notifications: [try Frame(command: 0x0043, body: Data(text.utf8)).encoded()])
    }
}
private actor ManagedTestSource: DownloadSource {
    private let wire: Data
    private var starts = 0
    init(_ bytes: Data) throws {
        func u32(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }) }
        let size = UInt32(bytes.count)
        wire = try Frame(command: 0x0245, body: u32(size)).encoded() + Frame(command: 0x0345, body: u32(size) + bytes).encoded() + Frame(command: 0x0445, body: u32(size)).encoded()
    }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) -> DownloadTransferStart {
        starts += 1; let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        pair.continuation.yield(.bytes(attempt: attempt, wire)); pair.continuation.yield(.windowEnded(attempt: attempt)); pair.continuation.finish()
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) {}
    func count() -> Int { starts }
}
private func managedSetup(_ fixture: C1Fixture, library: KoeLibrary, mode: DownloadRegistrationMode = .ordinary) async throws -> (DownloadRegistrationPolicy, [DownloadRequest]) {
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-C1-MANAGED-TEST"), firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-managed-\($0)", recordedTime: "20260101000000", byteCount: UInt64(fixture.bytes.count)) }
    let sessions = ManagedTestSessions(session), listing = RecordingListing(sessions: sessions, adapter: ManagedTestList(entries: entries))
    let snapshot = try await listing.refresh(); guard snapshot.isDownloadReady else { throw StoreIssue.invalidRequest }
    let choices = [try await listing.prepareSelection(entries[0], forceDownload: mode == .forcedDownload), try await listing.prepareSelection(entries[1], forceDownload: mode == .forcedDownload)]
    return (DownloadRegistrationPolicy(library: library, selections: choices, sessions: sessions, lists: listing, mode: mode),
        choices.map { .init(session: $0.session, entry: $0.entry, candidate: $0.candidate, forceDownload: $0.forceDownload) })
}
private func managedReport(_ stream: AsyncThrowingStream<DownloadEvent, any Error>) async throws -> DownloadReport {
    try await managedBounded {
        for try await event in stream { if case .finished(let report) = event { return report } }
        throw DownloadIssue.stateUnknown
    }
}
private struct CommitAcknowledgementLost: Error {}
private struct LostCommitPolicy: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(context) }
    func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(context, permit: permit) }
    func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(context, permit: permit, material: material) }
    func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(context, permit: permit, plan: plan) }
    func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        _ = try await base.commit(context, permit: permit, plan: plan, copy: copy)
        throw CommitAcknowledgementLost() // actual commit happened; only the acknowledgment is lost
    }
    func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(context, permit: permit, plan: plan) }
}
@Suite(.storeExecutor) struct DownloadManagedHandoffTests {
    @Test func realManagedQueueRequiresDurableReceiptAndRegisteredAcknowledgement() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (policy, requests) = try await managedSetup(fixture, library: library), source = try ManagedTestSource(fixture.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: policy)
        let id = try await queue.enqueue(requests[0]), stream = await queue.events(for: id)
        try await queue.start(); let report = try await managedReport(stream)
        #expect(report.registration?.state == .registered && report.registration?.permitsContinuation == true)
        guard case .saved(let copy) = report.download else { await queue.shutdown(); await library.close(); throw StoreIssue.invalidCompleteFile }
        #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        #expect(await source.count() == 1)
        let candidates = try await library.candidates(matching: .init(id: SourceID(), verifiedSerial: "SYNTHETIC-C1-MANAGED-TEST", originalName: requests[0].entry.originalName, recordedTime: requests[0].entry.recordedTime, byteCount: UInt64(fixture.bytes.count)))
        #expect(candidates.count == 1)
        await queue.shutdown(); await library.close()
    }
    @Test(arguments: [DownloadRegistrationMode.ordinary,.manualRetry,.forcedDownload], [false,true])
    func sameOriginContentReusesOrReplacesMissingCopyWithoutLosingTitleOrHistory(mode: DownloadRegistrationMode, damaged: Bool) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (initialPolicy, initialRequests) = try await managedSetup(fixture, library: library)
        let first = DownloadQueue(source: try ManagedTestSource(fixture.bytes), directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: initialPolicy)
        let firstID = try await first.enqueue(initialRequests[0]), firstEvents = await first.events(for: firstID)
        try await first.start(); let initial = try await managedReport(firstEvents); await first.shutdown()
        let recording = RecordingID(try #require(initial.registration?.recordingID)), copyID = try #require(initial.registration?.copyID)
        guard case .saved(let original) = initial.download else { await library.close(); throw StoreIssue.invalidCompleteFile }
        let key = recording.rawValue.uuidString.lowercased()
        try await library.withValidatedDatabase { db in try db.validatedWrite { try $0.execute(sql: "UPDATE logical_recordings SET title=? WHERE recording_id=?", arguments: ["synthetic-edited-title",key]) } }
        let (reusePolicy, requests) = try await managedSetup(fixture, library: library, mode: mode)
        let second = DownloadQueue(source: try ManagedTestSource(fixture.bytes), directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: reusePolicy)
        let secondID = try await second.enqueue(requests[0]), secondEvents = await second.events(for: secondID)
        try await second.start(); let reused = try await managedReport(secondEvents); await second.shutdown()
        #expect(reused.registration?.recordingID == recording.rawValue && reused.registration?.copyID == copyID)
        #expect(try Data(contentsOf: original.location) == fixture.bytes)
        if damaged { try Data("synthetic-corrupted-copy".utf8).write(to: original.location) }
        else { try FileManager.default.removeItem(at: original.location) } // external missing in this isolated fixture
        let (replacePolicy, retryRequests) = try await managedSetup(fixture, library: library, mode: mode)
        let third = DownloadQueue(source: try ManagedTestSource(fixture.bytes), directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: replacePolicy)
        let thirdID = try await third.enqueue(retryRequests[0]), thirdEvents = await third.events(for: thirdID)
        try await third.start(); let replacement = try await managedReport(thirdEvents); await third.shutdown()
        #expect(replacement.registration?.recordingID == recording.rawValue && replacement.registration?.copyID != copyID)
        #expect(try await library.recording(recording)?.registration.title == "synthetic-edited-title")
        let counts = try await library.withValidatedDatabase { db in try db.validatedRead { connection in
            [try Int.fetchOne(connection, sql: "SELECT count(*) FROM logical_recordings") ?? -1,
             try Int.fetchOne(connection, sql: "SELECT count(*) FROM local_copies") ?? -1]
        } }
        #expect(counts == [1,2])
        await library.close()
    }
    @Test func sameMetadataDifferentStrictContentKeepsBothActualManagedCopies() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (policy, requests) = try await managedSetup(fixture, library: library)
        let queue = DownloadQueue(source: try ManagedTestSource(fixture.bytes), directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: policy)
        let id = try await queue.enqueue(requests[0]), stream = await queue.events(for: id)
        try await queue.start(); let original = try await managedReport(stream); await queue.shutdown()
        var altered = Array(fixture.bytes); altered[altered.count - 1] ^= 1; altered.replaceSubrange(22..<26, with: [0,0,0,0])
        let crc = DownloadOgg.pageChecksum(altered)
        for i in 0..<4 { altered[22+i] = UInt8(truncatingIfNeeded: crc >> (i*8)) }
        let bytes = Data(altered); try DownloadOgg.validate(bytes)
        let (next, selected) = try await managedSetup(fixture, library: library)
        let another = DownloadQueue(source: try ManagedTestSource(bytes), directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: next)
        let otherID = try await another.enqueue(selected[0]), otherStream = await another.events(for: otherID)
        try await another.start(); let different = try await managedReport(otherStream); await another.shutdown()
        #expect(original.registration?.recordingID != different.registration?.recordingID)
        #expect(different.registration?.permitsContinuation == true)
        guard case .saved(let a) = original.download, case .saved(let b) = different.download else { await library.close(); throw StoreIssue.invalidCompleteFile }
        #expect(try Data(contentsOf: a.location) == fixture.bytes && Data(contentsOf: b.location) == bytes)
        await library.close()
    }

    @Test func managedCancellationJoinsPreparedOwnerBeforeReturningOrChangingItemState() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (policy, requests) = try await managedSetup(fixture, library: library), source = try ManagedTestSource(fixture.bytes), gate = ManagedTestGate()
        let cancelled = AsyncStream<Void>.makeStream()
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in if phase == .cancellationObserved { cancelled.continuation.yield(()) } },
            asynchronous: { phase, _ in if phase == .prepared { await gate.hold() } })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe, managedPolicy: policy)
        do {
            let id = try await queue.enqueue(requests[0]); _ = try await queue.enqueue(requests[1]); let stream = await queue.events(for: id)
            try await queue.start(); try await managedBounded { await gate.wait() }
            let cancellation = Task { await queue.cancelRemaining() }
            try await managedBounded { for await _ in cancelled.stream { break } }
            let snapshot = await queue.snapshot()
            #expect(snapshot.items.first { $0.id == id }?.state == .validating)
            #expect(await queue.report(for: id) == nil)
            gate.open(); await cancellation.value
            let report = try await managedReport(stream)
            #expect(report.registration?.permitsContinuation == true)
            #expect(await source.count() == 1)
            await queue.shutdown(); await library.close()
        } catch { gate.open(); await queue.shutdown(); await library.close(); throw error }
    }
    @Test func unknownCommitUsesDurableOperationLookupInsteadOfFailingOrRepeatingDownload() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (policy, requests) = try await managedSetup(fixture, library: library), source = try ManagedTestSource(fixture.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), managedPolicy: LostCommitPolicy(base: policy))
        let id = try await queue.enqueue(requests[0]), stream = await queue.events(for: id)
        try await queue.start(); let report = try await managedReport(stream)
        #expect(report.registration?.state == .registered && report.registration?.permitsContinuation == true)
        #expect(await source.count() == 1)
        guard case .saved(let copy) = report.download else { await queue.shutdown(); await library.close(); throw StoreIssue.invalidCompleteFile }
        #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        await queue.shutdown(); await library.close()
    }
    @Test func registrationFailurePreservesSavedFactAndRefusesImplicitOrManualQueueAdvance() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (policy, requests) = try await managedSetup(fixture, library: library), source = try ManagedTestSource(fixture.bytes)
        let gate = ManagedTestGate()
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in if phase == .beforeRequest { await gate.hold() } })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe, managedPolicy: policy)
        let id = try await queue.enqueue(requests[0]); let secondID = try await queue.enqueue(requests[1]); let stream = await queue.events(for: id)
        let secondStream = await queue.events(for: secondID)
        let start = Task { try await queue.start() }
        do {
            try await managedBounded { await gate.wait() }
            try await library.withValidatedDatabase { database in
                try database.validatedWrite { try $0.execute(sql: "CREATE TRIGGER managed_abort BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
            }
            gate.open(); try await start.value
            let report = try await managedReport(stream)
            #expect(report.registration?.permitsContinuation == false)
            guard case .saved(let copy) = report.download else { throw StoreIssue.invalidCompleteFile }
            #expect(try Data(contentsOf: copy.location) == fixture.bytes)
            await #expect(throws: DownloadIssue.busy) { try await queue.start() }
            #expect(await source.count() == 1)
            try await library.withValidatedDatabase { db in try db.validatedWrite { try $0.execute(sql: "DROP TRIGGER managed_abort") } }
            let repaired = try await queue.reconcileManaged(id)
            let updated = await queue.report(for: id)
            #expect(repaired.permitsContinuation && updated?.registration?.permitsContinuation == true)
            #expect(await source.count() == 1) // local resolution is NOT an automatic request
            try await queue.start() // explicit manual continuation, fully revalidated
            let next = try await managedReport(secondStream)
            let starts = await source.count()
            #expect(next.registration?.permitsContinuation == true && starts == 2)
            await queue.shutdown(); await library.close()
        } catch { gate.open(); start.cancel(); await queue.shutdown(); await library.close(); throw error }
    }
}
#endif
