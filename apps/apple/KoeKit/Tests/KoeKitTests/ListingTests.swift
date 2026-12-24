import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

func listingSession(_ name: String = "synthetic-card") -> SessionContext {
    SessionContext(generation: UUID(), identity: .verifiedSerial(name),
        firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
}
func listingFrame(_ range: ClosedRange<Int>) throws -> Data {
    let text = range.map { "\($0),synthetic-\($0),20260101000000,73;" }.joined()
    return try Frame(command: 0x43, body: Data(text.utf8)).encoded()
}

enum ListingMode: Sendable { case normal, repeatPrevious, repeatOnly, conflict, missing, wrongCoverage, staleID, wrongSession, lateError, unfinished, timeout, transportFailure, countDrift, staleCount }

actor ListingScript: ListingAdapter {
    let total: Int?
    var requested: [ClosedRange<Int>] = []
    let mode: ListingMode
    var countCalls = 0
    init(total: Int?, mode: ListingMode = .normal) { self.total = total; self.mode = mode }
    func independentCount(_ request: ListingRequest) -> ListingCountReply {
        countCalls += 1
        if mode == .staleCount { return ListingCountReply(request: ListingRequest(session: request.session), count: total) }
        return ListingCountReply(request: request, count: mode == .countDrift && countCalls > 1 ? 9 : total)
    }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        requested.append(request.range)
        if request.range.lowerBound == 1 { return ListingWindowReply(request: request, notifications: [try listingFrame(request.range)]) }
        var frames = [try listingFrame(request.range)]
        switch mode {
        case .repeatPrevious: frames.insert(try listingFrame(1...5), at: 0)
        case .repeatOnly: frames = [try listingFrame(1...3)]
        case .conflict:
            frames.insert(try Frame(command: 0x43, body: Data("1,synthetic-1,20260101000000,74;".utf8)).encoded(), at: 0)
        case .missing: frames = [try listingFrame(6...7)]
        case .wrongCoverage: frames = [try listingFrame(6...7), try listingFrame(9...9)]
        case .staleID:
            return ListingWindowReply(request: ListingWindowRequest(binding: ListingRequest(session: request.binding.session), range: request.range), notifications: frames)
        case .wrongSession:
            return ListingWindowReply(request: ListingWindowRequest(binding: ListingRequest(id: request.binding.id, session: listingSession("other-card")), range: request.range), notifications: frames)
        case .lateError: frames.append(try Frame(command: 0x0543).encoded())
        case .unfinished: return ListingWindowReply(request: request, notifications: frames, windowEnded: false)
        case .timeout: try await ContinuousClock().sleep(for: .seconds(30))
        case .transportFailure: throw ListingFailure.transportFailure
        default: break
        }
        return ListingWindowReply(request: request, notifications: frames)
    }
    func ranges() -> [ClosedRange<Int>] { requested }
}

@Suite struct ListingTests {
    @Test func readsEightAsTwoClosedWindows() async throws {
        let adapter = ListingScript(total: 8)
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let result = try await listing.refresh()
        #expect(result.isDownloadReady)
        #expect(result.snapshot.completeness == .complete)
        #expect(result.snapshot.entries.count == 8)
        #expect(result.snapshot.coveredRanges == [1...5, 6...8])
        #expect(await adapter.ranges() == [1...5, 6...8])
    }
    @Test func crossWindowDuplicatesDoNotCountTwiceOrHideMissingEntries() async throws {
        let adapter = ListingScript(total: 8, mode: .repeatPrevious)
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter).refresh()
        #expect(result.isDownloadReady)
        #expect(result.snapshot.entries.count == 8)
        #expect(result.snapshot.coveredRanges == [1...5, 6...8])
    }

    @Test(arguments: [ListingMode.repeatOnly, .conflict, .missing, .wrongCoverage, .staleID, .wrongSession, .lateError, .unfinished, .timeout, .transportFailure])
    func faultySecondWindowCannotReleaseDownloads(mode: ListingMode) async throws {
        let adapter = ListingScript(total: 8, mode: mode)
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter,
            configuration: ListingConfiguration(responseTimeout: mode == .timeout ? .milliseconds(50) : .seconds(2))).refresh()
        #expect(!result.isDownloadReady)
        #expect(result.failure != nil)
        #expect(result.snapshot.completeness == .partial)
        #expect(result.snapshot.entries.count == 5)
        #expect(result.snapshot.coveredRanges == [1...5])
    }

    @Test(arguments: [0, 1, 5, 6, 20, 21, 50, 100, 999, 1000])
    func independentCountControlsAllWindows(total: Int) async throws {
        let adapter = ListingScript(total: total)
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter).refresh()
        #expect(result.isDownloadReady)
        #expect(result.snapshot.entries.count == total)
        let ranges = await adapter.ranges()
        #expect(ranges.allSatisfy { $0.count <= 5 })
        #expect(ranges.flatMap(Array.init) == (total == 0 ? [] : Array(1...total)))
    }

    @Test(arguments: [ListingMode.countDrift, .staleCount])
    func countsAreIndependentBoundAndRechecked(mode: ListingMode) async throws {
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()),
            adapter: ListingScript(total: 8, mode: mode)).refresh()
        #expect(!result.isDownloadReady)
        #expect(result.snapshot.completeness != .complete)
        #expect(result.failure == (mode == .countDrift ? .countChanged : .staleResponse))
    }

    @Test(arguments: [nil, -1, 1001, Int.max])
    func unknownOrUnsafeCountsNeverBecomeEmptySuccess(total: Int?) async throws {
        let adapter = ListingScript(total: total)
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter).refresh()
        #expect(!result.isDownloadReady)
        #expect(result.snapshot.completeness == .unknown)
        #expect(await adapter.ranges().isEmpty)
    }

}
