#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
@testable import KoeStore

private struct RuntimeCheckpointFixture: Sendable {
    let fixture: C4ProcessFixture
    let library: KoeLibrary
    let store: TaskJournalStore
    let seed: TaskJournalItemSeed
    static func make() async throws -> Self {
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let listing = try await C4ProcessListing.make()
        let seed = try TaskJournalItemSeed(id: fixture.itemIDs[0], selection: listing.choices[0])
        let store = TaskJournalStore(library: library)
        // Historical fixture preparation, not a cold authorization or send.
        try await store.prepare(); try await store.createBatch(fixture.batchID, items: [seed])
        return .init(fixture: fixture, library: library, store: store, seed: seed)
    }
    func binding() -> TaskJournalAttemptBinding {
        .init(batchID: fixture.batchID, itemID: seed.id, attemptID: AttemptID(), runtimeItemID: UUID(),
            processEpoch: UUID(), targetBytes: seed.source.byteCount)
    }
}
private actor RuntimeHeldJournal: DownloadLifecycleJournal {
    let base: TaskJournalDownloadJournal
    let library: KoeLibrary
    let owner: LibraryTaskRuntimeOwner
    let activity: LibraryTaskActivity
    let gate: PR46Gate
    init(base: TaskJournalDownloadJournal, library: KoeLibrary, owner: LibraryTaskRuntimeOwner, activity: LibraryTaskActivity, gate: PR46Gate) {
        self.base = base; self.library = library; self.owner = owner; self.activity = activity; self.gate = gate
    }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        let call = try await library.beginTaskJournalRuntimeCall(activity, owner: owner)
        // A failed/unknown call deliberately is NOT completed in catch/deinit.
        try await base.record(checkpoint)
        if checkpoint.phase == .publishing { await gate.hold() }
        try await library.completeTaskJournalRuntimeCall(call, owner: owner)
    }
}

private func runtimeReservationAttempt(_ library: KoeLibrary, owner: LibraryTaskRuntimeOwner) async throws -> Result<LibraryTaskQuiescence, StoreIssue> {
    do { return .success(try await library.reserveTaskJournalQuiescence(owner: owner)) }
    catch let issue as StoreIssue { return .failure(issue) }
}

@Suite(.serialized, .storeExecutor) struct LibraryRuntimeCustodyTests {
    @Test func ordinaryCloseStillReleasesTheUnpinnedWriterLease() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        await library.close()
        let next = try await KoeLibrary.open(.openExisting(fixture.root))
        let owner = try await next.taskJournalRuntimeOwner()
        let reservation = try await next.reserveTaskJournalQuiescence(owner: owner)
        try await next.cancelTaskJournalQuiescence(reservation, owner: owner)
        await next.close()
        let process = try await RuntimeCustodyChild.reserve(fixture)
        #expect(process.reserved && process.issue == nil)
    }

    @Test func activePinSurvivesLogicalCloseAndReleasesOnlyAfterActualReturn() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let owner = try await library.taskJournalRuntimeOwner()
        let activity = try await library.beginTaskJournalActivity(owner: owner)
        await library.close()
        await #expect(throws: StoreIssue.closed) { try await library.recording(RecordingID()) }
        await #expect(throws: StoreIssue.closed) { try await library.reserveTaskJournalQuiescence(owner: owner) }
        let blocked = try await RuntimeCustodyChild.reserve(fixture)
        #expect(!blocked.reserved && blocked.issue == .writerBusy)
        try await library.retireTaskJournalActivity(activity, owner: owner)
        let free = try await RuntimeCustodyChild.reserve(fixture)
        #expect(free.reserved && free.issue == nil)
    }

    @Test func reservationIsExclusiveAndCancellationCannotAffectAnotherClaim() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let first = try await library.taskJournalRuntimeOwner(), second = try await library.taskJournalRuntimeOwner()
        let reservation = try await library.reserveTaskJournalQuiescence(owner: first)
        await #expect(throws: StoreIssue.writerBusy) { try await library.reserveTaskJournalQuiescence(owner: second) }
        await #expect(throws: StoreIssue.writerBusy) { try await library.beginTaskJournalActivity(owner: second) }
        await #expect(throws: StoreIssue.operationConflict) { try await library.cancelTaskJournalQuiescence(reservation, owner: second) }
        try await library.cancelTaskJournalQuiescence(reservation, owner: first)
        let activity = try await library.beginTaskJournalActivity(owner: second)
        await #expect(throws: StoreIssue.operationConflict) {
            let _: LibraryTaskPromotion<Int> = try await library.promoteTaskJournalQuiescence(reservation, owner: first) { _ in 99 }
        }
        await #expect(throws: StoreIssue.operationConflict) { try await library.cancelTaskJournalQuiescence(reservation, owner: first) }
        await #expect(throws: StoreIssue.writerBusy) { try await library.reserveTaskJournalQuiescence(owner: first) }
        try await library.retireTaskJournalActivity(activity, owner: second)
        await library.close()
    }

    @Test func twoFreshConcurrentCallersCannotBothReserve() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let first = try await library.taskJournalRuntimeOwner(), second = try await library.taskJournalRuntimeOwner()
        async let left = runtimeReservationAttempt(library, owner: first)
        async let right = runtimeReservationAttempt(library, owner: second)
        let (leftResult, rightResult) = try await (left, right)
        let outcomes = [(first, leftResult), (second, rightResult)]
        var successes = 0, rejected = 0
        for (owner, result) in outcomes {
            switch result {
            case .success(let reservation):
                successes += 1
                try await library.cancelTaskJournalQuiescence(reservation, owner: owner)
            case .failure(let issue): rejected += 1; #expect(issue == .writerBusy)
            }
        }
        #expect(successes == 1 && rejected == 1)
        await library.close()
    }

    @Test func overlappingWarmOwnersKeepDistinctPinsAndCannotCreateColdQuiescence() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let oldOwner = try await library.taskJournalRuntimeOwner(), newOwner = try await library.taskJournalRuntimeOwner()
        let old = try await library.beginTaskJournalActivity(owner: oldOwner)
        let current = try await library.beginTaskJournalActivity(owner: newOwner)
        let call = try await library.beginTaskJournalRuntimeCall(current, owner: newOwner)
        try await library.retireTaskJournalActivity(old, owner: oldOwner)
        await #expect(throws: StoreIssue.operationConflict) { try await library.retireTaskJournalActivity(old, owner: oldOwner) }
        await #expect(throws: StoreIssue.writerBusy) { try await library.reserveTaskJournalQuiescence(owner: oldOwner) }
        await library.close()
        let blocked = try await RuntimeCustodyChild.reserve(fixture)
        #expect(!blocked.reserved && blocked.issue == .writerBusy)
        try await library.completeTaskJournalRuntimeCall(call, owner: newOwner)
        try await library.retireTaskJournalActivity(current, owner: newOwner)
        let free = try await RuntimeCustodyChild.reserve(fixture)
        #expect(free.reserved && free.issue == nil)
    }

    @Test func firstCheckpointHoldsReservationThroughRealZeroByteWritesAndPromotion() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let f = try await RuntimeCheckpointFixture.make(), binding = f.binding()
        let owner = try await f.library.taskJournalRuntimeOwner(), competing = try await f.library.taskJournalRuntimeOwner()
        let reservation = try await f.library.reserveTaskJournalQuiescence(owner: owner)
        let busy = try await RuntimeCustodyChild.reserve(f.fixture)
        #expect(busy.issue == .writerBusy && !busy.reserved)
        let libraryID = f.fixture.root.libraryID, seed = f.seed
        let outcome = try await f.library.promoteTaskJournalQuiescence(reservation, owner: owner) { database in
            // Current operation lookup is a real read, not B_attempt_lookup's
            // future no-bound-attempt proof. This test exercises the atomic turn.
            #expect(try database.downloadResolution(OperationID()) == nil)
            try database.taskJournalStart(binding, item: seed, mode: .ordinary, replacing: nil, library: libraryID)
            let checkpoint = try DownloadLifecycleCheckpoint(itemID: binding.runtimeItemID, attemptID: binding.attemptID.rawValue,
                processEpoch: binding.processEpoch, sequence: 2, phase: .connecting, effectiveBytes: 0, targetBytes: binding.targetBytes)
            try database.taskJournalRecord(checkpoint, binding: binding, recording: nil, library: libraryID)
            return binding
        }
        #expect(try outcome.result.get().attemptID == binding.attemptID)
        #expect(outcome.unresolvedCall == nil)
        await #expect(throws: StoreIssue.writerBusy) { try await f.library.reserveTaskJournalQuiescence(owner: competing) }
        await #expect(throws: StoreIssue.operationConflict) {
            let _: LibraryTaskPromotion<Int> = try await f.library.promoteTaskJournalQuiescence(reservation, owner: owner) { _ in 99 }
        }
        let history = try #require(try await f.store.history(for: f.fixture.batchID))
        #expect(history.items.count == 1 && history.items[0].attempts.count == 1)
        let attempt = try #require(history.items[0].attempts.first)
        #expect(attempt.id == binding.attemptID && attempt.ordinal == 1)
        #expect(attempt.checkpoints.map(\.effectiveBytes) == [0, 0])
        #expect(attempt.checkpoints.map(\.phase) == [.waiting, .connecting])
        try await f.library.retireTaskJournalActivity(outcome.activity, owner: owner)
        await f.library.close()
    }

    @Test func lostCommitReturnKeepsItsActualActivityAndUnconfirmedCall() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let f = try await RuntimeCheckpointFixture.make(), binding = f.binding()
        let owner = try await f.library.taskJournalRuntimeOwner(), seed = f.seed, libraryID = f.fixture.root.libraryID
        let reservation = try await f.library.reserveTaskJournalQuiescence(owner: owner)
        let outcome: LibraryTaskPromotion<Int> = try await f.library.promoteTaskJournalQuiescence(reservation, owner: owner) { database in
            try database.taskJournalStart(binding, item: seed, mode: .ordinary, replacing: nil, library: libraryID)
            throw StoreIssue.storageUnavailable // actual transaction committed, return lost
        }
        if case .failure(let issue) = outcome.result { #expect(issue == .storageUnavailable) }
        else { Issue.record("Lost return must not claim a successful acknowledgement") }
        let call = try #require(outcome.unresolvedCall)
        await #expect(throws: StoreIssue.writerBusy) { try await f.library.retireTaskJournalActivity(outcome.activity, owner: owner) }
        // Resolve the real durable result; no caller boolean/history-as-grant.
        let history = try #require(try await f.store.history(for: f.fixture.batchID))
        #expect(history.items[0].attempts.count == 1 && history.items[0].currentAttemptID == binding.attemptID)
        #expect(history.items[0].attempts[0].checkpoints.map(\.effectiveBytes) == [0])
        try await f.library.completeTaskJournalRuntimeCall(call, owner: owner)
        try await f.library.retireTaskJournalActivity(outcome.activity, owner: owner)
        let next = try await f.library.reserveTaskJournalQuiescence(owner: owner)
        await #expect(throws: StoreIssue.operationConflict) { try await f.library.completeTaskJournalRuntimeCall(call, owner: owner) }
        try await f.library.cancelTaskJournalQuiescence(next, owner: owner)
        await f.library.close()
    }

    @Test func droppedActivityIsNotRetirementButUnusedReservationCanBeAbandoned() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let owner = try await library.taskJournalRuntimeOwner()
        var activity: LibraryTaskActivity? = try await library.beginTaskJournalActivity(owner: owner)
        weak var retained = activity
        activity = nil
        #expect(retained != nil)
        await #expect(throws: StoreIssue.writerBusy) { try await library.reserveTaskJournalQuiescence(owner: owner) }
        try await library.retireTaskJournalActivity(try #require(retained), owner: owner)
        var reservation: LibraryTaskQuiescence? = try await library.reserveTaskJournalQuiescence(owner: owner)
        weak var unused = reservation
        await library.close()
        let blocked = try await RuntimeCustodyChild.reserve(fixture)
        #expect(blocked.issue == .writerBusy)
        reservation = nil
        #expect(unused == nil)
        let free = try await RuntimeCustodyChild.reserve(fixture)
        #expect(free.reserved && free.issue == nil)
    }

    @Test func staleAndForeignTokensCannotReleaseOrPromoteTheCurrentOwner() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), oldLibrary = try await KoeLibrary.open(.createNew(fixture.root))
        let oldOwner = try await oldLibrary.taskJournalRuntimeOwner()
        let oldActivity = try await oldLibrary.beginTaskJournalActivity(owner: oldOwner)
        try await oldLibrary.retireTaskJournalActivity(oldActivity, owner: oldOwner)
        let oldReservation = try await oldLibrary.reserveTaskJournalQuiescence(owner: oldOwner)
        try await oldLibrary.cancelTaskJournalQuiescence(oldReservation, owner: oldOwner)
        await oldLibrary.close()
        let current = try await KoeLibrary.open(.openExisting(fixture.root)), owner = try await current.taskJournalRuntimeOwner()
        let activity = try await current.beginTaskJournalActivity(owner: owner)
        await #expect(throws: StoreIssue.operationConflict) { try await current.retireTaskJournalActivity(oldActivity, owner: oldOwner) }
        await #expect(throws: StoreIssue.operationConflict) { try await oldLibrary.retireTaskJournalActivity(oldActivity, owner: oldOwner) }
        await #expect(throws: StoreIssue.operationConflict) {
            let _: LibraryTaskPromotion<Int> = try await current.promoteTaskJournalQuiescence(oldReservation, owner: oldOwner) { _ in 1 }
        }
        await #expect(throws: StoreIssue.writerBusy) { try await current.reserveTaskJournalQuiescence(owner: owner) }
        try await current.retireTaskJournalActivity(activity, owner: owner)
        await current.close()
    }

    @Test func actualPublishingAcknowledgementPinsAcrossLogicalCloseUntilQueueRetires() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let owner = try await library.taskJournalRuntimeOwner()
        let activity = try await library.beginTaskJournalActivity(owner: owner) // before any C4 action
        let listing = try await C4ProcessListing.make(), selected = listing.choices[0], gate = PR46Gate()
        let adapter = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: fixture.batchID)
        let source = PR46Source(bytes: try c4ProcessPayload(0), traffic: PR46Traffic())
        let policy = DownloadRegistrationPolicy(library: library, selection: selected, sessions: listing.sessions, lists: listing.listing, batchID: fixture.batchID)
        let wrapper = RuntimeHeldJournal(base: adapter, library: library, owner: owner, activity: activity, gate: gate)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.root.location.appendingPathComponent("audio")),
            clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: wrapper)
        do {
            _ = try await queue.enqueue(.init(session: selected.session, entry: selected.entry, candidate: selected.candidate, forceDownload: selected.forceDownload))
            let queued = try #require(await queue.snapshot().items.first)
            try await adapter.approve([try TaskJournalQueueApproval(queued: queued, selection: selected, stableItemID: fixture.itemIDs[0])])
            try await queue.start(); try await pr46Bounded { await gate.ready() }
            #expect(await source.attempts().count == 1)
            await library.close()
            await #expect(throws: StoreIssue.writerBusy) { try await library.retireTaskJournalActivity(activity, owner: owner) }
            let blocked = try await RuntimeCustodyChild.reserve(fixture)
            #expect(!blocked.reserved && blocked.issue == .writerBusy)
            gate.open(); await queue.shutdown()
            // No automatic release by the forwarding wrapper. The real Queue
            // shutdown barrier returned; all successful record calls returned.
            try await library.retireTaskJournalActivity(activity, owner: owner)
            let free = try await RuntimeCustodyChild.reserve(fixture)
            #expect(free.reserved && free.issue == nil)
        } catch { gate.open(); await queue.shutdown(); try? await library.retireTaskJournalActivity(activity, owner: owner); await library.close(); throw error }
    }

    @Test func kernelKillAndReapReleasesARealClosedLibraryPinForANewProcess() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        await library.close()
        let holder = try await RuntimeCustodyChild.hold(fixture)
        do {
            let beforeKill = try await RuntimeCustodyChild.reserve(fixture)
            #expect(!beforeKill.reserved && beforeKill.issue == .writerBusy)
            try await RuntimeCustodyChild.killAndReap(holder)
            let afterKill = try await RuntimeCustodyChild.reserve(fixture)
            #expect(afterKill.reserved && afterKill.issue == nil)
        } catch { try? await RuntimeCustodyChild.killAndReap(holder); throw error }
    }

    @Test func cancellationBeforeFirstCheckpointCannotPromoteOrWrite() async throws {
        await RuntimeCustodyChild.performIfRequested()
        let fixture = try C4ProcessFixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let owner = try await library.taskJournalRuntimeOwner()
        let reservation = try await library.reserveTaskJournalQuiescence(owner: owner)
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate.stream { break }
            return try await library.promoteTaskJournalQuiescence(reservation, owner: owner) { _ in 123 }
        }
        task.cancel(); gate.continuation.yield(()); gate.continuation.finish()
        var cancelled = false
        do { _ = try await task.value } catch is CancellationError { cancelled = true }
        #expect(cancelled)
        try await library.cancelTaskJournalQuiescence(reservation, owner: owner)
        let activity = try await library.beginTaskJournalActivity(owner: owner)
        try await library.retireTaskJournalActivity(activity, owner: owner)
        await library.close()
    }
}
#endif
