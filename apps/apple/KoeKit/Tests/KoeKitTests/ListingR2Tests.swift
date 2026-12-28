import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

private actor R2RefreshAdapter: ListingAdapter {
    private var windows = 0
    private var pending: (ListingWindowRequest, CheckedContinuation<ListingWindowReply, any Error>)?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 1) }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        windows += 1
        if windows == 1 { return ListingWindowReply(request: request, notifications: [try listingFrame(1...1)]) }
        return try await withCheckedThrowingContinuation { continuation in
            pending = (request,continuation)
            for arrival in arrivals { arrival.resume() }
            arrivals.removeAll()
        }
    }
    func registered() async {
        if pending != nil { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
    func release() throws {
        guard let (request,continuation) = pending else { return }
        pending = nil
        continuation.resume(returning: ListingWindowReply(request: request, notifications: [try listingFrame(1...1)]))
    }
}

private actor R2HeldInventory: CandidateInventory {
    private var pending: CheckedContinuation<[CandidateCopy], any Error>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    func copies() async throws -> [CandidateCopy] {
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            for arrival in arrivals { arrival.resume() }
            arrivals.removeAll()
        }
    }
    func registered() async {
        if pending != nil { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
    func release() { let continuation = pending; pending = nil; continuation?.resume(returning: []) }
}

@Suite struct ListingR2CandidateTests {
    @Test func candidateQueryWhileRefreshSuspendedIsBusyWithoutCancellingRefresh() async throws {
        let adapter = R2RefreshAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let before = try await listing.snapshot()
        let entry = try #require(before.entries.first)
        let refreshing = Task { try await listing.refresh() }
        await adapter.registered()
        await #expect(throws: ListingFailure.busy) { try await listing.candidate(for: entry) }
        try await adapter.release()
        let after = try await refreshing.value
        #expect(after.isDownloadReady)
        #expect(after.failure == nil)
        #expect(await listing.currentResult()?.isDownloadReady == true)
    }
    @Test func nonexistentCandidateQueryDoesNotClearConfirmedViewOrChoice() async throws {
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: ListingScript(total: 1))
        let before = try await listing.snapshot()
        let entry = try #require(before.entries.first)
        let intent = try await listing.selectionIntent(for: entry)
        let missing = RecordingEntry(index: "99", originalName: "not-listed", recordedTime: "20260101000000", byteCount: 73)
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.candidate(for: missing) }
        #expect(await listing.currentResult()?.snapshot == before)
        #expect(try await listing.selectionIntent(for: entry) == intent)
        #expect(try await listing.candidate(for: entry) == .none)
    }
    @Test func staleCandidateCompletionDoesNotInvalidateNewlyRefreshedView() async throws {
        let inventory = R2HeldInventory()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: ListingScript(total: 1), inventory: inventory)
        let before = try await listing.snapshot()
        let entry = try #require(before.entries.first)
        let query = Task { try await listing.candidate(for: entry) }
        await inventory.registered()
        let fresh = try await listing.refresh()
        #expect(fresh.isDownloadReady)
        await inventory.release()
        await #expect(throws: ListingFailure.invalidated) { try await query.value }
        #expect(await listing.currentResult()?.snapshot == fresh.snapshot)
        _ = try await listing.selectionIntent(for: entry)
    }
}

private struct R2RepeatedWindowAdapter: ListingAdapter {
    let newCount: Int
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 8) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        if request.range.lowerBound == 1 { return ListingWindowReply(request: request, notifications: [try listingFrame(1...5)]) }
        let old = try Frame(command: 0x43, body: Data("91,synthetic-1,2026-01-01 00:00:00,73;".utf8)).encoded()
        return ListingWindowReply(request: request, notifications: [old, try listingFrame(6...(5 + newCount))])
    }
}

@Suite struct ListingR2WindowTests {
    @Test(arguments: [2, 3, 4])
    func renumberedOldEntryCannotFillHoleOrExpandNewWindow(newCount: Int) async throws {
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()),
            adapter: R2RepeatedWindowAdapter(newCount: newCount)).refresh()
        #expect(result.isDownloadReady == (newCount == 3))
        #expect(result.snapshot.entries.count == (newCount == 3 ? 8 : 5))
        #expect(result.snapshot.coveredRanges == (newCount == 3 ? [1...5, 6...8] : [1...5]))
        if newCount == 2 { #expect(result.failure == .protocolFailure(.incompleteList)) }
        if newCount == 4 { #expect(result.failure == .protocolFailure(.invalidList)) }
    }
}
