import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

// No short wall-clock race: only the inventory timeout is fired by the test,
// after both the suspended lookup and its timeout waiter have registered.
private actor R1Deadline: ListingDeadline {
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    func wait(for duration: Duration, kind: ListingDeadlineKind) async throws {
        if case .response = kind { try await ContinuousClock().sleep(for: duration); return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiters[id] = continuation
                for arrival in arrivals { arrival.resume() }
                arrivals.removeAll()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
    func registered() async {
        if !waiters.isEmpty { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
    func fire() {
        let active = waiters.values
        waiters.removeAll()
        for waiter in active { waiter.resume() }
    }
}
private actor R1SuspendedInventory: CandidateInventory {
    private var pending: CheckedContinuation<[CandidateCopy], any Error>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private(set) var cancelled = false
    func copies() async throws -> [CandidateCopy] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[CandidateCopy], any Error>) in
                if Task.isCancelled { cancelled = true; continuation.resume(throwing: CancellationError()); return }
                pending = continuation
                for arrival in arrivals { arrival.resume() }
                arrivals.removeAll()
            }
        } onCancel: { Task { await self.cancel() } }
    }
    private func cancel() { cancelled = true; pending?.resume(throwing: CancellationError()); pending = nil }
    func registered() async {
        if pending != nil { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
}
private struct R1InventoryFault: Error {}
private struct R1FailingInventory: CandidateInventory {
    func copies() throws -> [CandidateCopy] { throw R1InventoryFault() }
}

@Suite struct ListingR1DeadlineTests {
    @Test func inventoryTimeoutCancelsCooperatingLookupAndHasItsOwnError() async throws {
        let inventory = R1SuspendedInventory(), deadline = R1Deadline()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: SelectionAdapter(), inventory: inventory,
            configuration: ListingConfiguration(deadline: deadline))
        let snapshot = try await listing.snapshot()
        let entry = try #require(snapshot.entries.first)
        let task = Task { try await listing.candidate(for: entry) }
        await inventory.registered()
        await deadline.registered()
        await deadline.fire()
        await #expect(throws: ListingFailure.inventoryTimeout) { try await task.value }
        #expect(await inventory.cancelled)
        #expect(await listing.currentResult() == nil)
    }

    @Test func cancelledInventoryLookupNeverEscapesAsAnUnmappedError() async throws {
        let inventory = R1SuspendedInventory(), deadline = R1Deadline()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: SelectionAdapter(), inventory: inventory,
            configuration: ListingConfiguration(deadline: deadline))
        let snapshot = try await listing.snapshot()
        let entry = try #require(snapshot.entries.first)
        let task = Task { try await listing.candidate(for: entry) }
        await inventory.registered()
        await deadline.registered()
        task.cancel()
        await #expect(throws: ListingFailure.invalidated) { try await task.value }
        #expect(await inventory.cancelled)
    }

    @Test func listProvidingHasOneDocumentedErrorVocabulary() async throws {
        let missing: any ListProviding = RecordingListing(sessions: SessionStub(context: nil), adapter: SelectionAdapter())
        await #expect(throws: ListingFailure.sessionChanged) { try await missing.snapshot() }
        let failing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: SelectionAdapter(), inventory: R1FailingInventory())
        let provider: any ListProviding = failing
        let snapshot = try await provider.snapshot()
        let entry = try #require(snapshot.entries.first)
        await #expect(throws: ListingFailure.inventoryFailure) { try await provider.candidate(for: entry) }
    }
}
