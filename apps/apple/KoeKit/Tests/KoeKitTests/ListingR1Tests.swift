import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

private func r1Entry(_ name: String = "synthetic-1", stamp: String = "20260101000000", index: String = "1") -> RecordingEntry {
    RecordingEntry(index: index, originalName: name, recordedTime: stamp, byteCount: 73)
}
private func r1Copies(_ session: SessionContext, states: [CandidateState], stamp: String = "20260101000000") -> [CandidateCopy] {
    states.enumerated().map { number, state in
        CandidateCopy(sourceIdentity: session.identity, location: URL(fileURLWithPath: "/synthetic/\(number)"),
            entry: r1Entry(stamp: stamp), state: state, contentDigest: "synthetic-digest")
    }
}
actor R1PageAdapter: ListingAdapter {
    enum Shape: Sendable { case localWindow, zeroBasedFirst, localFrame, duplicateRenumbered, sameFrameConflict, repeatedOnly }
    let shape: Shape
    init(_ shape: Shape) { self.shape = shape }
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 8) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        if request.range.lowerBound == 1 {
            if case .zeroBasedFirst = shape {
                let rows = (1...5).map { "\($0 - 1),synthetic-\($0),20260101000000,73;" }.joined()
                return ListingWindowReply(request: request, notifications: [try Frame(command: 0x43, body: Data(rows.utf8)).encoded()])
            }
            return ListingWindowReply(request: request, notifications: [try listingFrame(1...5)])
        }
        func frame(_ rows: String) throws -> Data { try Frame(command: 0x43, body: Data(rows.utf8)).encoded() }
        let stamp = "20260101000000"
        let frames: [Data]
        switch shape {
        case .localWindow, .zeroBasedFirst: frames = [try frame((6...8).enumerated().map { "\($0.offset + 1),synthetic-\($0.element),\(stamp),73;" }.joined())]
        case .localFrame: frames = try (6...8).map { try frame("1,synthetic-\($0),\(stamp),73;") }
        case .duplicateRenumbered:
            frames = [try frame("1,synthetic-6,\(stamp),73;2,synthetic-7,\(stamp),73;3,synthetic-8,\(stamp),73;"), try frame("9,synthetic-6,\(stamp),73;")]
        case .sameFrameConflict: frames = [try frame("1,synthetic-6,\(stamp),73;1,synthetic-7,\(stamp),73;3,synthetic-8,\(stamp),73;")]
        case .repeatedOnly: frames = [try frame("9,synthetic-1,\(stamp),73;8,synthetic-2,\(stamp),73;7,synthetic-3,\(stamp),73;")]
        }
        return ListingWindowReply(request: request, notifications: frames)
    }
}

@Suite struct ListingR1Tests {
    @Test func multipleVerifiedCopiesArePreservedForForcedDownload() async throws {
        let session = listingSession()
        let copies = r1Copies(session, states: [.verified, .verified])
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(), inventory: SuppliedCandidateInventory(copies))
        _ = try await listing.refresh()
        let selection = try await listing.prepareSelection(r1Entry(), forceDownload: true)
        #expect(selection.downloadRequired)
        #expect(selection.candidate == .ambiguous(copies))
    }

    @Test func allUnavailableCandidatesCanBeDownloadedAgain() async throws {
        let session = listingSession()
        let copies = r1Copies(session, states: [.missing, .damaged])
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(), inventory: SuppliedCandidateInventory(copies))
        _ = try await listing.refresh()
        let selection = try await listing.prepareSelection(r1Entry())
        #expect(selection.downloadRequired && selection.retainNewIfCandidateUnavailable)
        #expect(selection.candidate == .ambiguous(copies))
    }

    @Test func anotherEntryChangingDoesNotAuthorizeASecondPrepareCall() async throws {
        let adapter = SelectionAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let seen = try await listing.snapshot()
        await adapter.replace("1,synthetic-1,20260101000000,73;2,synthetic-2,20260101000000,75;")
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.revalidate(seen) }
        #expect(await listing.currentResult() == nil)
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry()) }
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry()) }
    }

    @Test func changingCardsWithSameMetadataCannotBeSilentlyAdopted() async throws {
        let sessions = SessionStub(context: listingSession("first-card"))
        let listing = RecordingListing(sessions: sessions, adapter: SelectionAdapter())
        let seen = try await listing.snapshot()
        await sessions.replace(with: listingSession("second-card"))
        await #expect(throws: ListingFailure.sessionChanged) { try await listing.revalidate(seen) }
        #expect(await listing.currentResult() == nil)
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry()) }
    }

    @Test(arguments: [R1PageAdapter.Shape.localWindow, .zeroBasedFirst, .localFrame, .duplicateRenumbered])
    func responseLocalIndicesNeverBecomeGlobalCoverage(shape: R1PageAdapter.Shape) async throws {
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: R1PageAdapter(shape)).refresh()
        #expect(result.isDownloadReady)
        #expect(result.snapshot.entries.count == 8)
        #expect(result.snapshot.coveredRanges == [1...5, 6...8])
    }

    @Test(arguments: [R1PageAdapter.Shape.sameFrameConflict, .repeatedOnly])
    func indexConflictsOrRepeatedRecordsCannotFillMissingCoverage(shape: R1PageAdapter.Shape) async throws {
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: R1PageAdapter(shape)).refresh()
        #expect(!result.isDownloadReady)
        #expect(result.snapshot.entries.count == 5)
    }

    @Test func candidateTimeUsesTheSameNormalizationAsReceivedRecords() async throws {
        let session = listingSession()
        let copies = r1Copies(session, states: [.verified], stamp: "2026-01-01 00:00:00")
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(), inventory: SuppliedCandidateInventory(copies))
        _ = try await listing.refresh()
        #expect(try await listing.candidate(for: r1Entry()) == .candidate(copies[0]))
    }
}

@Suite struct ListingR1BindingTests {
    @Test func intentBindsTheSeenSnapshotSessionAndForceChoice() async throws {
        let session = listingSession()
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter())
        let seen = try await listing.snapshot()
        let intent = try await listing.selectionIntent(for: r1Entry(), forceDownload: true)
        let selected = try await listing.prepareSelection(intent)
        #expect(selected.userSnapshot == seen)
        #expect(selected.session == session)
        #expect(selected.forceDownload && selected.downloadRequired)
        _ = try await listing.snapshot()
        await #expect(throws: ListingFailure.invalidated) { try await listing.prepareSelection(intent) }
        let newIntent = try await listing.selectionIntent(for: r1Entry(), forceDownload: false)
        #expect(try await listing.prepareSelection(newIntent).forceDownload == false)
    }

    @Test func sameSerialNewSessionStillRequiresExplicitReadAndNewChoice() async throws {
        let sessions = SessionStub(context: listingSession())
        let listing = RecordingListing(sessions: sessions, adapter: SelectionAdapter())
        let seen = try await listing.snapshot()
        let intent = try await listing.selectionIntent(for: r1Entry())
        await sessions.replace(with: listingSession())
        await #expect(throws: ListingFailure.sessionChanged) { try await listing.revalidate(seen) }
        await #expect(throws: ListingFailure.invalidated) { try await listing.prepareSelection(intent) }
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry()) }
        _ = try await listing.snapshot()
        let chosenAgain = try await listing.selectionIntent(for: r1Entry())
        #expect(try await listing.prepareSelection(chosenAgain).downloadRequired)
    }

    @Test func expectedAndChosenDatesNormalizeAndIllegalDatesAreExplicit() async throws {
        let session = listingSession()
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter())
        let seen = try await listing.snapshot()
        let alternate = ListSnapshot(session: seen.session, independentCount: seen.independentCount,
            entries: seen.entries.map { RecordingEntry(index: $0.index, originalName: $0.originalName, recordedTime: "2026-01-01 00:00:00", byteCount: $0.byteCount) },
            coveredRanges: seen.coveredRanges, completeness: .complete)
        _ = try await listing.revalidate(alternate)
        let intent = try await listing.selectionIntent(for: r1Entry(stamp: "2026-01-01 00:00:00"))
        #expect(try await listing.prepareSelection(intent).entry.recordedTime == "20260101000000")
        await #expect(throws: ListingFailure.protocolFailure(.invalidList)) {
            try await listing.selectionIntent(for: r1Entry(stamp: "20260230000000"))
        }
        let badCopies = r1Copies(session, states: [.verified], stamp: "2026-02-30 00:00:00")
        let bad = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(), inventory: SuppliedCandidateInventory(badCopies))
        _ = try await bad.snapshot()
        await #expect(throws: ListingFailure.protocolFailure(.invalidList)) { try await bad.candidate(for: r1Entry()) }
    }

    @Test func crossWindowRenumberedDuplicateIsNotConflictButCannotFillAHole() throws {
        let previous = try ListResponse.decode(notifications: [listingFrame(1...5)], independentCount: 5)
        let frame = try Frame(command: 0x43, body: Data("9,synthetic-1,2026-01-01 00:00:00,73;1,synthetic-6,20260101000000,73;2,synthetic-7,20260101000000,73;".utf8)).encoded()
        #expect(throws: ProtocolFailure.incompleteList) { try ListResponse.decodeWindow(notifications: [frame], range: 6...8, previous: previous) }
    }
}

@Suite struct ListingR1RepeatedPrepareTests {
    @Test func prepareItselfInvalidatesOnOtherEntryChangeAndCannotRetryAgainstUnseenView() async throws {
        let adapter = SelectionAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        _ = try await listing.snapshot()
        await adapter.replace("1,synthetic-1,20260101000000,73;2,synthetic-2,20260101000000,75;")
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.prepareSelection(r1Entry(), forceDownload: true) }
        #expect(await listing.currentResult() == nil)
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry(), forceDownload: true) }
        _ = try await listing.snapshot()
        #expect(try await listing.prepareSelection(r1Entry(), forceDownload: true).downloadRequired)
    }

    @Test func prepareItselfInvalidatesOnSameMetadataDifferentCard() async throws {
        let sessions = SessionStub(context: listingSession("first-card"))
        let listing = RecordingListing(sessions: sessions, adapter: SelectionAdapter())
        _ = try await listing.snapshot()
        await sessions.replace(with: listingSession("second-card"))
        await #expect(throws: ListingFailure.sessionChanged) { try await listing.prepareSelection(r1Entry()) }
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry()) }
    }

    @Test func forceDoesNotBypassCardSideSameNameAmbiguity() async throws {
        let adapter = SelectionAdapter()
        await adapter.replace("1,synthetic-1,20260101000000,73;2,synthetic-1,20260101000000,74;")
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let result = try await listing.refresh()
        #expect(!result.isDownloadReady)
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(r1Entry(), forceDownload: true) }
    }
}
