#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeDownload
import KoeSession
@testable import KoeStore

// A refused first checkpoint must not need a restart. Occupancy ends only when
// persistent history proves what the refused write left behind.
@Suite(.serialized, .storeExecutor) struct C4HotRetryRecoveryTests {
    private func coldRetrySaves(_ old: C4RetryOld, replacing: AttemptID, ordinals: [UInt64]) async throws {
        let cold = try await C4RuntimeColdNew.make(old)
        try await cold.journal.authorizeColdRetry(approval: cold.approval, replacing: replacing)
        let report = try await cold.run()
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(report.registration?.state == .registered)
        #expect(try Data(contentsOf: copy.location) == old.fixture.bytes)
        let counts = await cold.source.counts()
        #expect(counts.1.count == 1 && counts.2 == [0])
        #expect(try await old.item().attempts.map(\.ordinal) == ordinals)
        try await cold.queue.retireLifecycle()
    }

    @Test(arguments: C4RetryPartFault.allCases)
    func refusedHotRetryRetiresAndRetriesAgainInTheSameProcess(fault: C4RetryPartFault) async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture
        let receipt = try await old.receipt(), previous = try await old.currentAttempt()
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        try old.disturb(receipt, fault)
        #expect(try await next.run().download == .failed(.storageFailure))
        let counts = await next.source.counts(), refused = try await old.item()
        #expect(counts.0 == 0 && counts.1.isEmpty)
        #expect(refused.currentAttemptID == previous && refused.attempts.count == 1)
        #expect(await c4Occupancy(f.library) == .writerBusy) // a finished report retires nothing
        #expect(await c2Issue { try await next.queue.retireLifecycle() } == nil)
        #expect(await c4Occupancy(f.library) == nil)
        try old.undo(receipt, fault)
        try await coldRetrySaves(old, replacing: previous, ordinals: [1, 2])
        #expect(await c4Reopen(f) == nil)
        await old.cleanup()
    }

    // The refused approval never took the library: nothing can be given back.
    @Test func approvalRefusedBeforeItTookTheLibraryDoesNotBlockRetirement() async throws {
        let f = try await PR46Fixture.make(count: 1)
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library))
        let queue = DownloadQueue(source: f.source(), directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: journal)
        _ = try await queue.enqueue(f.request())
        let approval = try await c4DurableApproval(queue, fixture: f, stable: ItemID())
        await f.library.close()
        #expect(await c2Issue { try await journal.approve([approval]) } == .closed)
        #expect(await c2Issue { try await queue.retireLifecycle() } == nil)
        #expect(await c2Issue { try await queue.retireLifecycle() } == nil)
        #expect(await c4Reopen(f) == nil)
        await f.cleanup()
    }

    @Test func explicitResolutionLetsTheSameQueueRetryItsRefusedItem() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), receipt = try await old.receipt()
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        try old.disturb(receipt, .moved)
        #expect(try await next.run().download == .failed(.storageFailure))
        try old.undo(receipt, .moved)
        #expect(await c2Issue { try await next.journal.resolveUnconfirmedJournal() } == nil)
        try await next.queue.retry(next.runtime)
        let report = try await c4DurableFinished(await next.queue.events(for: next.runtime))
        guard case .saved = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(await next.source.counts().1.count == 1)
        #expect(try await old.item().attempts.map(\.ordinal) == [1, 2])
        try await next.queue.retireLifecycle()
        #expect(await c4Occupancy(old.fixture.library) == nil)
        await old.cleanup()
    }

    @Test func recheckThatRegistersTheOldAttemptRefusesTheRetryButReleasesOccupancy() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture, receipt = try await old.receipt()
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        try old.disturb(receipt, .published)
        let checked = try await LocalRepair(library: f.library).recheck()
        #expect(checked.items.first(where: { $0.operationID == receipt.intent.operationID })?.registration == .registered)
        #expect(try await next.run().download == .failed(.storageFailure))
        #expect(await next.source.counts().1.isEmpty)
        #expect(await c2Issue { try await next.queue.retireLifecycle() } == nil)
        #expect(await c4Occupancy(f.library) == nil)
        // The registered copy is the outcome now, so nothing is downloaded again.
        let copies = try await LibraryCandidateInventory(library: f.library).copies(for: f.choices[0].entry, source: f.choices[0].source)
        #expect(copies.map(\.state) == [.verified])
        #expect(try await old.item().attempts.count == 1)
        #expect(await c4Reopen(f) == nil)
        await old.cleanup()
    }

    @Test func cancellationDuringTheReviewReleasesOccupancyTheSameWay() async throws {
        // Two earlier attempts: the cooperative check runs while reviewing the older one.
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture
        let second = try await C4RetryNew.make(old, selection: try await old.fresh(), stopPublication: true)
        try await second.authorize(old)
        guard case .failed = try await second.run().download else { throw PR46SetupFailure.incompleteControl }
        let previous = try await old.currentAttempt(), gate = PR46Gate(), cancel = C4CancelAtNextStatement()
        let third = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await third.authorize(after: second)
        try await cancel.install(on: f.library)
        let stream = await third.queue.events(for: third.runtime)
        let start = Task { await gate.hold(); try await third.queue.start() }
        await gate.ready(); cancel.arm(start); gate.open()
        try await start.value
        #expect(start.isCancelled)
        #expect(try await c4DurableFinished(stream).download == .cancelled)
        let counts = await third.source.counts(), item = try await old.item()
        #expect(counts.0 == 0 && counts.1.isEmpty)
        #expect(item.currentAttemptID == previous && item.attempts.count == 2)
        #expect(await c2Issue { try await third.queue.retireLifecycle() } == nil)
        #expect(await c4Occupancy(f.library) == nil)
        try await coldRetrySaves(old, replacing: previous, ordinals: [1, 2, 3])
        await old.cleanup()
    }

    @Test(arguments: [false, true])
    func firstHistoryWriteFailureStillAllowsReopeningAfterAccessReturns(duringApproval: Bool) async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID()
        let state = f.reference.location.appendingPathComponent("state")
        defer { _ = chmod(state.path, 0o700) }
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), managedPolicy: f.policy(), lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request()), approval = try await c4DurableApproval(queue, fixture: f, stable: stable)
        if duringApproval {
            repairMode(state, 0o500)
            #expect(await c2Issue { try await journal.approve([approval]) } == .storageUnavailable)
        } else {
            try await journal.approve([approval])
            let stream = await queue.events(for: runtime)
            repairMode(state, 0o500)
            try await queue.start()
            #expect(try await c4DurableFinished(stream).download == .failed(.storageFailure))
        }
        #expect(await source.traffic().attempts.isEmpty)
        repairMode(state, 0o700)
        #expect(await c4Occupancy(f.library) == .writerBusy)
        #expect(await c2Issue { try await queue.retireLifecycle() } == nil)
        #expect(await c4Occupancy(f.library) == nil)
        await f.library.close()
        let reopened = try await KoeLibrary.open(.openExisting(f.reference))
        let history = try await TaskJournalStore(library: reopened).history(for: batch)
        if duringApproval { #expect(history == nil) } else { #expect(history?.items.map(\.attempts.count) == [0]) }
        await reopened.close(); await f.cleanup()
    }

    @Test func unknownHistoryKeepsOccupancyAndACommittedStartIsSettledAsCommitted() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture
        let receipt = try await old.receipt(), previous = try await old.currentAttempt()
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        try old.disturb(receipt, .moved)
        let first = try DownloadLifecycleCheckpoint(itemID: next.runtime, attemptID: UUID(), processEpoch: UUID(), sequence: 1,
            phase: .connecting, effectiveBytes: 0, targetBytes: UInt64(f.bytes.count))
        #expect(await c2Issue { try await next.journal.record(first) } == .operationConflict)

        // History cannot be read at all.
        let state = f.reference.location.appendingPathComponent("state"), away = f.parent.appendingPathComponent("state-away")
        try FileManager.default.moveItem(at: state, to: away)
        #expect(await c2Issue { try await next.journal.resolveUnconfirmedJournal() } != nil)
        try FileManager.default.moveItem(at: away, to: state)
        #expect(await c4Occupancy(f.library) == .writerBusy)

        // History is readable, but somebody else's attempt is current.
        let stranger = UUID()
        try c4InsertSecondAttempt(f.reference, item: old.stable, attempt: stranger, epoch: UUID(), bytes: f.bytes.count)
        #expect(await c2Issue { try await next.queue.retireLifecycle() } == .writerBusy)
        #expect(await c4Occupancy(f.library) == .writerBusy)
        try c4RemoveSecondAttempt(f.reference, item: old.stable, attempt: stranger, previous: previous)

        // The same start did commit and only its answer was lost.
        try c4InsertSecondAttempt(f.reference, item: old.stable, attempt: first.attemptID, epoch: first.processEpoch, bytes: f.bytes.count)
        #expect(await c2Issue { try await next.queue.retireLifecycle() } == nil)
        #expect(await c4Occupancy(f.library) == nil)
        #expect(try await old.item().attempts.map(\.id) == [previous, AttemptID(first.attemptID)])
        await old.cleanup()
    }

    @Test(arguments: [false, true])
    func beginThatNeverReturnedAnOperationCanBeRetriedWarm(intentCommitted: Bool) async throws {
        let f = try await PR46Fixture.make(), kept = try await c4KeptCopy(f), batch = BatchID(), base = c4Policy(f, batch)
        let policy: any ManagedDownloadPolicy
        if intentCommitted { policy = C4BeginReturnLost(base: base) } else { policy = await c4DisconnectedPolicy(f, batch) }
        let old = try await c4RefusedBegin(f, batch: batch, kept: kept, base: base, policy: policy)
        let attempt = try await old.currentAttempt()
        #expect(try await old.item().attempts.first?.operationID == nil)
        switch try await DownloadRegistrationHandoff(library: f.library).localReview(forAttempt: attempt) {
        case .noBoundOperation: #expect(!intentCommitted)
        case .bound(_, let review): #expect(intentCommitted && review.receiptObservation == .noReceiptForBoundIntent)
        default: Issue.record("Refused begin left an unexpected C2 fact")
        }
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        #expect(await c2Issue { try await next.authorize(old) } == nil)
        let report = try await next.run()
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        let copied = try Data(contentsOf: copy.location), original = try Data(contentsOf: kept.location)
        #expect(copied == f.bytes && original == f.bytes)
        #expect(await next.source.counts().2 == [0])
        #expect(try await old.item().attempts.map(\.ordinal) == [1, 2])
        try await next.queue.retireLifecycle()
        #expect(await c4Occupancy(f.library) == nil)
        await old.cleanup()
    }

    // Library, batch and attempt agree; only the recording source differs. The
    // matching rows are the control: nothing else causes the refusal.
    @Test(arguments: [false, true], [false, true])
    func sameOwnershipWithADifferentSourceIsRefused(warm: Bool, sourceMatches: Bool) async throws {
        let old: C4RetryOld
        if warm {
            let f = try await PR46Fixture.make(), kept = try await c4KeptCopy(f), batch = BatchID()
            old = try await c4RefusedBegin(f, batch: batch, kept: kept, base: c4Policy(f, batch), policy: await c4DisconnectedPolicy(f, batch))
        } else {
            old = try await C4RetryOld.make(managed: false)
            try await old.queue.retireLifecycle()
        }
        let f = old.fixture, entry = f.choices[0].entry, attempt = try await old.currentAttempt(), template = f.intent()
        try await DownloadRegistrationHandoff(library: f.library).persistIntent(.init(libraryID: template.libraryID, operationID: OperationID(),
            attemptID: attempt, batchID: old.batch, itemID: ItemID(old.runtime), recordingID: RecordingID(),
            source: .init(id: SourceID(), verifiedSerial: template.source.verifiedSerial,
                          originalName: f.choices[sourceMatches ? 0 : 1].entry.originalName, recordedTime: entry.recordedTime, byteCount: entry.byteCount),
            selection: template.selection, mode: .ordinary))
        let expected: StoreIssue? = sourceMatches ? nil : .operationConflict
        if warm {
            let next = try await C4RetryNew.make(old, selection: try await old.fresh())
            #expect(await c2Issue { try await next.authorize(old) } == expected)
            #expect(await next.source.counts().1.isEmpty)
            await next.queue.shutdown()
        } else {
            let next = try await C4RuntimeColdNew.make(old)
            #expect(await c2Issue { try await next.journal.authorizeColdRetry(approval: next.approval, replacing: attempt) } == expected)
            #expect(await next.source.counts().1.isEmpty)
            await next.queue.shutdown()
        }
        await old.cleanup()
    }
}
#endif
