import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport

private struct DownloadR1ThrowingList: ListProviding {
    let baseline: ListSnapshot
    let error: ListingFailure
    func snapshot() -> ListSnapshot { baseline }
    func revalidate(_ expected: ListSnapshot) throws -> ListSnapshot { throw error }
    func candidate(for entry: RecordingEntry) -> CandidateMatch { .none }
}
private struct DownloadR1VerifiedSource: DownloadSource {
    let verifier: DownloadSelectionVerifier
    let source: DownloadScriptedSource
    func verify(_ request: DownloadRequest) async -> DownloadVerification { await verifier.check(request) }
    func begin(_ request: DownloadRequest, attempt: UUID) async -> DownloadTransferStart { await source.begin(request, attempt: attempt) }
    func end(attempt: UUID) async { await source.end(attempt: attempt) }
}
private actor DownloadR1RealListAdapter: ListingAdapter {
    let sessions: SessionStub
    let replacement: SessionContext
    var swap = false
    init(sessions: SessionStub, replacement: SessionContext) { self.sessions = sessions; self.replacement = replacement }
    func arm() { swap = true }
    func independentCount(_ request: ListingRequest) async -> ListingCountReply {
        if swap { swap = false; await sessions.replace(with: replacement) }
        return ListingCountReply(request: request, count: 1)
    }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        ListingWindowReply(request: request, notifications: [try Frame(command: 0x43, body: Data("1,synthetic,20260101000000,73;".utf8)).encoded()])
    }
}

@Suite struct DownloadR1VerifierTests {
    @Test(arguments: [ListingFailure.sessionChanged, .selectionChanged, .unverifiedIdentity, .ambiguousCandidate, .countChanged])
    func definitiveListingChangesInvalidateSelections(error: ListingFailure) async throws {
        let request = downloadRequest()
        let baseline = ListSnapshot(session: request.session, independentCount: 1, entries: [request.entry], coveredRanges: [1...1], completeness: .complete)
        let verifier = DownloadSelectionVerifier(sessions: SessionStub(context: request.session),
            lists: DownloadR1ThrowingList(baseline: baseline, error: error), baseline: baseline)
        #expect(await verifier.check(request) == .changed)
    }

    @Test(arguments: [ListingFailure.busy, .incomplete, .invalidated, .unknownCount, .inventoryTimeout, .protocolFailure(.timeout), .transportFailure])
    func inconclusiveListingErrorsRemainUnknown(error: ListingFailure) async throws {
        let request = downloadRequest()
        let baseline = ListSnapshot(session: request.session, independentCount: 1, entries: [request.entry], coveredRanges: [1...1], completeness: .complete)
        let verifier = DownloadSelectionVerifier(sessions: SessionStub(context: request.session),
            lists: DownloadR1ThrowingList(baseline: baseline, error: error), baseline: baseline)
        #expect(await verifier.check(request) == .unknown)
    }

    @Test func realRecordingListingCardSwapPermanentlyBlocksOldQueueEvenAfterEnvironmentRecovers() async throws {
        let request = downloadRequest(), source = DownloadScriptedSource()
        let sessions = SessionStub(context: request.session)
        let other = SessionContext(generation: UUID(), identity: .verifiedSerial("other-synthetic-card"), firmware: request.session.firmware)
        let adapter = DownloadR1RealListAdapter(sessions: sessions, replacement: other)
        let listing = RecordingListing(sessions: sessions, adapter: adapter)
        let baseline = try await listing.snapshot()
        let verifier = DownloadSelectionVerifier(sessions: sessions, lists: listing, baseline: baseline)
        await adapter.arm()
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: DownloadR1VerifiedSource(verifier: verifier, source: source), directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(request)
        try await queue.start()
        #expect(await queue.failureHistory(for: id) == [.reselectRequired])
        #expect(await source.attempts().isEmpty)
        await sessions.replace(with: request.session)
        _ = try await listing.snapshot()
        #expect(await verifier.check(request) == .unchanged)
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(id) }
        #expect(await source.attempts().isEmpty)
        await queue.shutdown()
    }
}
