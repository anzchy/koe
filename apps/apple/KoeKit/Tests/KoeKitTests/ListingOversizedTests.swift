import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport

private let oversized = RecordingEntry(index: "2", originalName: "synthetic-long", recordedTime: "20260101000001",
                                       byteCount: ReceiveLimits.maximumFileBytes + 1)
private let ordinary = RecordingEntry(index: "1", originalName: "synthetic-short", recordedTime: "20260101000000", byteCount: 73)

private struct OversizedList: ListingAdapter {
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 2) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        let rows: [String] = [ordinary, oversized].map { entry -> String in
            "\(entry.index),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }
        let frame = try Frame(command: 0x43, body: Data(rows.joined().utf8)).encoded()
        return ListingWindowReply(request: request, notifications: [frame])
    }
}

/// A recording above the file limit is listed, but nothing lets it be downloaded.
@Suite struct ListingOversizedTests {
    private func read() async throws -> (RecordingListing, ListSnapshot, SessionStub) {
        let sessions = SessionStub(context: listingSession())
        let listing = RecordingListing(sessions: sessions, adapter: OversizedList())
        let result = try await listing.refresh()
        try #require(result.isDownloadReady)
        return (listing, result.snapshot, sessions)
    }
    private func authorize(_ snapshot: ListSnapshot, _ targets: [RecordingEntry]) throws -> CardDownloadAuthorization {
        try CardDownloadAuthorization(snapshot: snapshot, targets: targets, outputDirectory: FileManager.default.temporaryDirectory,
                                      confirmedTargets: true, confirmedOutput: true)
    }

    @Test func itDoesNotHideTheOtherRecordings() async throws {
        let (_, snapshot, _) = try await read()
        #expect(snapshot.entries == [ordinary, oversized])
        #expect(snapshot.completeness == .complete)
    }

    @Test func itCannotBeSelectedAndTheViewStaysValid() async throws {
        let (listing, snapshot, _) = try await read()
        await #expect(throws: ListingFailure.exceedsFileLimit) { try await listing.selectionIntent(for: oversized) }
        await #expect(throws: ListingFailure.exceedsFileLimit) { try await listing.prepareSelection(oversized, forceDownload: true) }
        await #expect(throws: ListingFailure.exceedsFileLimit) { try await listing.candidate(for: oversized) }
        #expect(await listing.currentResult()?.snapshot == snapshot)
        #expect(try await listing.prepareSelection(ordinary).downloadRequired)
    }

    @Test func onlyOtherRecordingsCanBeAuthorized() async throws {
        let (_, snapshot, _) = try await read()
        #expect(try authorize(snapshot, [ordinary]).targets == [ordinary])
        #expect(throws: CardDownloadFailure.invalidTarget) { try authorize(snapshot, [oversized]) }
        #expect(throws: CardDownloadFailure.invalidTarget) { try authorize(snapshot, [ordinary, oversized]) }
    }

    @Test func itDoesNotStopTheCheckBeforeAnotherDownload() async throws {
        let (listing, snapshot, sessions) = try await read()
        let verifier = DownloadSelectionVerifier(sessions: sessions, lists: listing, baseline: snapshot)
        #expect(await verifier.check(DownloadRequest(session: snapshot.session, entry: ordinary, candidate: .none)) == .unchanged)
        #expect(await verifier.check(DownloadRequest(session: snapshot.session, entry: oversized, candidate: .none)) != .unchanged)
    }

    // Only a listed row may be that long. The strict reader keeps its limit.
    @Test func strictReaderStillRefusesIt() throws {
        let row = "1,\(oversized.originalName),\(oversized.recordedTime),\(oversized.byteCount);"
        let frame = try Frame(command: 0x43, body: Data(row.utf8)).encoded()
        #expect(throws: ProtocolFailure.invalidList) { try ListResponse.decode(notifications: [frame], independentCount: 1) }
        #expect(try ListResponse.decodeWindow(notifications: [frame], range: 1...1).map(\.byteCount) == [oversized.byteCount])
    }
}
