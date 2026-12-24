import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

private func selectionEntry(index: String = "1", size: UInt64 = 73) -> RecordingEntry {
    RecordingEntry(index: index, originalName: "synthetic-1", recordedTime: "20260101000000", byteCount: size)
}
private func selectionCopy(_ source: SessionContext, state: CandidateState = .verified, name: String = "copy") -> CandidateCopy {
    CandidateCopy(sourceIdentity: source.identity, location: URL(fileURLWithPath: "/synthetic/\(name)"),
        entry: selectionEntry(index: "99"), state: state, contentDigest: "synthetic-content")
}
actor SelectionAdapter: ListingAdapter {
    var text = "1,synthetic-1,20260101000000,73;2,synthetic-2,20260101000000,74;"
    func replace(_ text: String) { self.text = text }
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 2) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        ListingWindowReply(request: request, notifications: [try Frame(command: 0x43, body: Data(text.utf8)).encoded()])
    }
}
actor MutableCandidateInventory: CandidateInventory {
    var values: [CandidateCopy]
    init(_ values: [CandidateCopy]) { self.values = values }
    func replace(_ values: [CandidateCopy]) { self.values = values }
    func copies() -> [CandidateCopy] { values }
}

@Suite struct ListingSelectionTests {
    @Test func sameSourceCandidateAndForceDownloadPreserveUserEdits() async throws {
        let session = listingSession()
        let copy = selectionCopy(session)
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(),
            inventory: SuppliedCandidateInventory([copy]))
        _ = try await listing.refresh()
        #expect(try await listing.candidate(for: selectionEntry()) == .candidate(copy))
        let normal = try await listing.prepareSelection(selectionEntry())
        #expect(!normal.downloadRequired)
        #expect(normal.candidate == .candidate(copy))
        let forced = try await listing.prepareSelection(selectionEntry(), forceDownload: true)
        #expect(forced.downloadRequired)
        #expect(forced.preserveExistingUserEdits)
        #expect(!forced.restoreDeletedUserEdits)
        #expect(forced.keepSourceIndependent)
        #expect(forced.retainNewIfCandidateUnavailable)
    }

    @Test(arguments: [CandidateState.missing, .damaged])
    func unavailableCopyRequiresNewCopyWithoutRestoringDeletedEdits(state: CandidateState) async throws {
        let session = listingSession()
        let copy = selectionCopy(session, state: state)
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(),
            inventory: SuppliedCandidateInventory([copy]))
        _ = try await listing.refresh()
        let selected = try await listing.prepareSelection(selectionEntry())
        #expect(selected.candidate == .candidate(copy))
        #expect(selected.downloadRequired && selected.retainNewIfCandidateUnavailable)
        #expect(!selected.restoreDeletedUserEdits)
    }

    @Test func deletingCopyReturnsEntryToDownloadAndOtherCardContentStaysIndependent() async throws {
        let session = listingSession()
        let inventory = MutableCandidateInventory([selectionCopy(session)])
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: SelectionAdapter(), inventory: inventory)
        _ = try await listing.refresh()
        #expect(try await listing.prepareSelection(selectionEntry()).downloadRequired == false)
        await inventory.replace([selectionCopy(listingSession("other-card"))])
        let selected = try await listing.prepareSelection(selectionEntry())
        #expect(selected.candidate == .none)
        #expect(selected.downloadRequired && selected.keepSourceIndependent)
        #expect(selected.source == session.identity)
    }

    @Test func reorderMatchesMetadataInsteadOfOldIndex() async throws {
        let adapter = SelectionAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter)
        let old = try await listing.snapshot()
        await adapter.replace("2,synthetic-1,20260101000000,73;1,synthetic-2,20260101000000,74;")
        _ = try await listing.revalidate(old)
        let selected = try await listing.prepareSelection(selectionEntry())
        #expect(selected.entry.index == "2")
        #expect(selected.entry.originalName == "synthetic-1")
    }

    @Test func metadataChangeRequiresReselectionAndAmbiguousCopiesDoNotAuthorize() async throws {
        let session = listingSession()
        let adapter = SelectionAdapter()
        let listing = RecordingListing(sessions: SessionStub(context: session), adapter: adapter,
            inventory: SuppliedCandidateInventory([selectionCopy(session), selectionCopy(session, name: "other-copy")]))
        let old = try await listing.snapshot()
        await #expect(throws: ListingFailure.ambiguousCandidate) { try await listing.prepareSelection(selectionEntry()) }
        await adapter.replace("1,synthetic-1,20260101000000,75;2,synthetic-2,20260101000000,74;")
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.revalidate(old) }
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.prepareSelection(selectionEntry()) }
    }

    @Test func failedAndUnknownListsCannotProvideCandidates() async throws {
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: ListingScript(total: nil))
        _ = try await listing.refresh()
        await #expect(throws: ListingFailure.incomplete) { try await listing.candidate(for: selectionEntry()) }
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(selectionEntry()) }
    }
}
