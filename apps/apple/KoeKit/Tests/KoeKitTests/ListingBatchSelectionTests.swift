import Foundation
import KoeProtocol
import KoeSession
import KoeTestSupport
import Testing

private actor CountingAdapter: ListingAdapter {
    private var sizes: [UInt64]
    private(set) var windows = 0
    init(_ sizes: [UInt64]) { self.sizes = sizes }
    func resizeLast() { sizes[sizes.count - 1] += 1 }
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: sizes.count) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        windows += 1
        var text = ""
        for number in request.range { text += "\(number),batch-\(number),20260101000000,\(sizes[number - 1]);" }
        return ListingWindowReply(request: request, notifications: [try Frame(command: 0x43, body: Data(text.utf8)).encoded()])
    }
}

/// Refuses one recording, as a library does for an unsettled download.
private struct RefusingInventory: TargetedCandidateInventory {
    let refused: String
    func copies() async throws -> [CandidateCopy] { throw ListingFailure.inventoryFailure }
    func copies(for entry: RecordingEntry, source: IdentityEvidence) async throws -> [CandidateCopy] {
        if entry.originalName == refused { throw ListingFailure.inventoryFailure }
        return []
    }
}

@Suite struct ListingBatchSelectionTests {
    private func listing(_ adapter: CountingAdapter, _ inventory: any CandidateInventory = SuppliedCandidateInventory()) -> RecordingListing {
        RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter, inventory: inventory)
    }

    @Test func severalRecordingsNeedOneNewReadOfTheList() async throws {
        let adapter = CountingAdapter([10, 20, 30, 40, 50, 60, 70]), listing = listing(adapter)
        let shown = try await listing.snapshot()
        #expect(await adapter.windows == 2) // two pages
        let chosen = [shown.entries[6], shown.entries[0], shown.entries[3]]
        let selections = try await listing.prepareSelections(chosen)
        #expect(await adapter.windows == 4)
        #expect(selections.map(\.entry.originalName) == ["batch-7", "batch-1", "batch-4"])
        #expect(selections.allSatisfy { $0.downloadRequired && $0.userSnapshot == shown })
        // Exactly what the single call returns.
        #expect(try await listing.prepareSelection(chosen[0]) == selections[0])
    }

    @Test func changedListRefusesAllOfThem() async throws {
        let adapter = CountingAdapter([10, 20, 30]), listing = listing(adapter)
        let shown = try await listing.snapshot()
        await adapter.resizeLast()
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.prepareSelections(Array(shown.entries.prefix(2))) }
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelections(Array(shown.entries.prefix(1))) }
    }

    @Test func oneRefusedRecordingRefusesAllOfThem() async throws {
        let adapter = CountingAdapter([10, 20]), listing = listing(adapter, RefusingInventory(refused: "batch-2"))
        let shown = try await listing.snapshot()
        await #expect(throws: ListingFailure.inventoryFailure) { try await listing.prepareSelections(shown.entries) }
    }

    @Test func nothingChosenIsRefusedWithoutAReadAndKeepsTheView() async throws {
        let adapter = CountingAdapter([10]), listing = listing(adapter)
        let shown = try await listing.snapshot()
        await #expect(throws: ListingFailure.selectionChanged) { try await listing.prepareSelections([]) }
        #expect(await adapter.windows == 1)
        #expect(try await listing.prepareSelections(shown.entries).count == 1)
    }
}
