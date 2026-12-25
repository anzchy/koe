import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

actor HeldListingAdapter: ListingAdapter {
    private var pending: (ListingWindowRequest, CheckedContinuation<ListingWindowReply, any Error>)?
    private var arrival: [CheckedContinuation<Void, Never>] = []
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 1) }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        try await withCheckedThrowingContinuation { continuation in
            pending = (request, continuation)
            for waiter in arrival { waiter.resume() }
            arrival.removeAll()
        }
    }
    func waitForWindow() async {
        if pending != nil { return }
        await withCheckedContinuation { arrival.append($0) }
    }
    func release() throws {
        guard let (request, continuation) = pending else { return }
        let reply = ListingWindowReply(request: request, notifications: [try listingFrame(1...1)])
        pending = nil
        continuation.resume(returning: reply)
    }
}
private struct ChangingSessionAdapter: ListingAdapter {
    let sessions: SessionStub
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 8) }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        if request.range.lowerBound == 6 { await sessions.replace(with: listingSession()) }
        return ListingWindowReply(request: request, notifications: [try listingFrame(request.range)])
    }
}
private struct ChangingInventory: CandidateInventory {
    let sessions: SessionStub
    func copies() async -> [CandidateCopy] { await sessions.replace(with: listingSession("other-card")); return [] }
}

@Suite struct ListingIsolationTests {
    @Test func invalidationRejectsLateReplyAndCannotRestoreCachedReadiness() async throws {
        let adapter = HeldListingAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let task = Task { try await listing.refresh() }
        await adapter.waitForWindow()
        await listing.invalidate()
        try await adapter.release()
        let result = try await task.value
        #expect(!result.isDownloadReady)
        #expect(result.failure == .invalidated)
        #expect(await listing.currentResult() == nil)
    }

    @Test func taskCancellationCannotAcceptAReplyAlreadyInFlight() async throws {
        let adapter = HeldListingAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let task = Task { try await listing.refresh() }
        await adapter.waitForWindow()
        task.cancel()
        try await adapter.release()
        let result = try await task.value
        #expect(!result.isDownloadReady)
        #expect(result.failure == .invalidated)
    }

    @Test func concurrentReadDoesNotMixWindows() async throws {
        let adapter = HeldListingAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let task = Task { try await listing.refresh() }
        await adapter.waitForWindow()
        await #expect(throws: ListingFailure.busy) { try await listing.refresh() }
        try await adapter.release()
        #expect(try await task.value.isDownloadReady)
    }

    @Test func sessionGenerationChangesStopAtLastCompleteWindow() async throws {
        let sessions = SessionStub(context: listingSession())
        let result = try await RecordingListing(sessions: sessions, adapter: ChangingSessionAdapter(sessions: sessions)).refresh()
        #expect(!result.isDownloadReady)
        #expect(result.failure == .sessionChanged)
        #expect(result.snapshot.completeness == .partial)
        #expect(result.snapshot.entries.count == 5)
    }

    @Test func sessionChangeDuringCandidateLookupCannotReturnSelectionInstructions() async throws {
        let sessions = SessionStub(context: listingSession())
        let listing = RecordingListing(sessions: sessions, adapter: ListingScript(total: 1), inventory: ChangingInventory(sessions: sessions))
        let snapshot = try await listing.snapshot()
        let entry = try #require(snapshot.entries.first)
        await #expect(throws: ListingFailure.sessionChanged) { try await listing.prepareSelection(entry, forceDownload: true) }
    }

    @Test func weakIdentityMayBeObservedButCannotAuthorizeDownloadOrMatchCopies() async throws {
        let session = SessionContext(generation: UUID(), identity: .weakAdvertisement(manufacturerPrefix: Data(repeating: 1, count: 6), name: "synthetic"),
            firmware: FirmwareEvidence(advertisementVersion: "0.1.8", deviceInformationVersion: "0.1.8"))
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: ListingScript(total: 1))
        let result = try await listing.refresh()
        #expect(result.snapshot.completeness == .complete)
        #expect(!result.isDownloadReady)
        let entry = try #require(result.snapshot.entries.first)
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(entry) }
    }

    @Test func unavailableSessionDoesNotReturnEmptySuccess() async throws {
        let listing = RecordingListing(sessions: SessionStub(context: nil), adapter: ListingScript(total: 0))
        await #expect(throws: ListingFailure.sessionChanged) { try await listing.refresh() }
        #expect(await listing.currentResult() == nil)
    }
}
