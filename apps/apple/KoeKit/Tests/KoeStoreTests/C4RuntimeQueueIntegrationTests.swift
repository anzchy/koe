#if os(macOS)
import Foundation
import Testing
import GRDB
@testable import KoeDownload
@testable import KoeStore

@Suite(.serialized, .storeExecutor) struct C4RuntimeQueueIntegrationTests {
    @Test func approvedRealAdapterPinsUntilItsQueueIsIrreversiblySealed() async throws {
        let f = try await PR46Fixture.make(count: 1), id = ItemID(), batch = BatchID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let queue = DownloadQueue(source: f.source(), directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: journal)
        _ = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: id)])
        await f.library.close()
        do { let unexpected = try await KoeLibrary.open(.openExisting(f.reference)); await unexpected.close(); Issue.record("Unretired adapter lost its actual pin") }
        catch { #expect(error as? StoreIssue == .writerBusy) }
        await queue.shutdown() // C4 opt-in shutdown now seals BEFORE notifying
        do { try await queue.start(); Issue.record("Sealed Queue restarted") }
        catch { #expect(error as? DownloadIssue == .staleAttempt) }
        let reopened = try await KoeLibrary.open(.openExisting(f.reference)); await reopened.close()
        await f.cleanup()
    }

    @Test func missingWrapperRetirementIsBusyUntilTheActualNotificationIsForwarded() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library))
        let wrapper = C4RuntimeForwardingJournal(journal, drop: true)
        let queue = DownloadQueue(source: f.source(), directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: wrapper)
        _ = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        await queue.shutdown()
        let rival = try await f.library.taskJournalRuntimeOwner()
        await #expect(throws: StoreIssue.writerBusy) { _ = try await f.library.reserveTaskJournalQuiescence(owner: rival) }
        try await wrapper.forwardCaptured()
        let reserved = try await f.library.reserveTaskJournalQuiescence(owner: rival)
        try await wrapper.forwardCaptured() // old replay cannot drop new reservation
        let other = try await f.library.taskJournalRuntimeOwner()
        await #expect(throws: StoreIssue.writerBusy) { _ = try await f.library.reserveTaskJournalQuiescence(owner: other) }
        let proof = try #require(await wrapper.captured())
        let foreign = DownloadQueueRetirement(identity: UUID(), runtimeItems: proof.runtimeItems, terminalAttempts: proof.terminalAttempts)
        await #expect(throws: StoreIssue.operationConflict) { try await journal.retireQueue(foreign) }
        try await f.library.cancelTaskJournalQuiescence(reserved, owner: rival)
        await f.cleanup()
    }

    @Test func warmRetryOldTenSemanticsKeepIndependentPinsAndSealTheOldRuntime() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        let rival = try await old.fixture.library.taskJournalRuntimeOwner()
        await #expect(throws: StoreIssue.writerBusy) { _ = try await old.fixture.library.reserveTaskJournalQuiescence(owner: rival) }
        let report = try await next.run()
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == old.fixture.bytes)
        await next.queue.shutdown()
        let held = try await old.fixture.library.reserveTaskJournalQuiescence(owner: rival)
        do { try await old.queue.start(); Issue.record("Old warm Queue restarted after handoff") }
        catch { #expect(error as? DownloadIssue == .staleAttempt) }
        try await old.fixture.library.cancelTaskJournalQuiescence(held, owner: rival)
        await old.cleanup()
    }

    @Test func sameRootRivalsCannotBothReserveAndUnusedCancellationDoesNotPromote() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        try await old.queue.retireLifecycle()
        let first = try await C4RuntimeColdNew.make(old), second = try await C4RuntimeColdNew.make(old)
        let previous = try await c4RuntimePrevious(old)
        async let a = c2Issue { try await first.journal.authorizeColdRetry(approval: first.approval, replacing: previous) }
        async let b = c2Issue { try await second.journal.authorizeColdRetry(approval: second.approval, replacing: previous) }
        let (one, two) = await (a, b)
        let outcomes = [one, two]
        #expect(outcomes.filter { $0 == nil }.count == 1)
        let winner = outcomes[0] == nil ? first : second
        let before = try c4Files(old.fixture.reference)
        await winner.queue.cancelRemaining()
        try await winner.journal.cancelColdRetryAuthorization()
        #expect(try c4Files(old.fixture.reference) == before)
        let firstCounts = await first.source.counts(), secondCounts = await second.source.counts()
        #expect(firstCounts.1.isEmpty && secondCounts.1.isEmpty)
        let owner = try await old.fixture.library.taskJournalRuntimeOwner()
        let held = try await old.fixture.library.reserveTaskJournalQuiescence(owner: owner)
        try await old.fixture.library.cancelTaskJournalQuiescence(held, owner: owner)
        await first.queue.shutdown(); await second.queue.shutdown(); await old.cleanup()
    }

    @Test func unretiredPublisherAndUnreturnedWrapperAckBlockActualColdAuthorization() async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID(), gate = PR46Gate()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let wrapper = C4RuntimeForwardingJournal(journal, gate: gate)
        let policy = DownloadRegistrationPolicy(library: f.library, selections: f.choices, sessions: f.sessions, lists: f.listing, batchID: batch)
        let queue = DownloadQueue(source: f.source(), directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: wrapper)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime)
        try await queue.start(); await gate.ready()
        let fresh = try await f.listing.refresh(); let selection = try await f.listing.prepareSelection(fresh.snapshot.entries[0])
        let challenger = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let q = DownloadQueue(source: f.source(), directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: challenger)
        _ = try await q.enqueue(.init(session: selection.session, entry: selection.entry, candidate: selection.candidate, forceDownload: selection.forceDownload))
        let item = try #require(await q.snapshot().items.first)
        let approval = try TaskJournalQueueApproval(queued: item, selection: selection, stableItemID: stable, mode: .manualRetry)
        let oldAttempt = try #require(try await TaskJournalStore(library: f.library).history(for: batch)?.items.first?.currentAttemptID)
        await #expect(throws: StoreIssue.writerBusy) { try await challenger.authorizeColdRetry(approval: approval, replacing: oldAttempt) }
        await f.library.close()
        do { let unexpected = try await KoeLibrary.open(.openExisting(f.reference)); await unexpected.close(); Issue.record("Logical close erased live publishing custody") }
        catch { #expect(error as? StoreIssue == .writerBusy) }
        gate.open(); _ = try await c4DurableFinished(stream)
        await queue.shutdown(); await q.shutdown()
        let reopened = try await KoeLibrary.open(.openExisting(f.reference)); await reopened.close()
        await f.cleanup()
    }

    @Test func actualColdCommitLostReturnRequiresDurableEchoBeforePinRetires() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        try await old.queue.retireLifecycle()
        let next = try await C4RuntimeColdNew.make(old, observer: { _ in throw StoreIssue.storageUnavailable })
        let previous = try await c4RuntimePrevious(old)
        try await next.journal.authorizeColdRetry(approval: next.approval, replacing: previous)
        let report = try await next.run()
        #expect(report.download == .failed(.storageFailure))
        #expect(await next.source.counts().1.isEmpty)
        let history = try #require(try await TaskJournalStore(library: old.fixture.library).history(for: old.batch)?.items.first(where: { $0.id == old.stable }))
        #expect(history.attempts.count == 2 && history.attempts[1].checkpoints.map(\.effectiveBytes) == [0, 0])
        // A finished/report boundary is NOT retirement; the unresolved call pins.
        let owner = try await old.fixture.library.taskJournalRuntimeOwner()
        await #expect(throws: StoreIssue.writerBusy) { _ = try await old.fixture.library.reserveTaskJournalQuiescence(owner: owner) }
        try await next.journal.resolveUnconfirmedJournal()
        try await next.queue.retireLifecycle()
        let held = try await old.fixture.library.reserveTaskJournalQuiescence(owner: owner)
        try await next.queue.retireLifecycle() // late idempotent notification
        try await old.fixture.library.cancelTaskJournalQuiescence(held, owner: owner)
        await old.cleanup()
    }

    @Test func unknownPartAndRegisteredStrongFactsRefuseWithoutAnySource() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        try await old.queue.retireLifecycle()
        let receipt = try await old.receipt(), f = old.fixture
        let part = f.reference.location.appendingPathComponent(receipt.part.value)
        let moved = f.parent.appendingPathComponent("retained-unknown-part")
        try FileManager.default.moveItem(at: part, to: moved)
        let next = try await C4RuntimeColdNew.make(old)
        await #expect(throws: StoreIssue.operationConflict) { try await next.journal.authorizeColdRetry(approval: next.approval, replacing: try await c4RuntimePrevious(old)) }
        #expect(await next.source.counts().1.isEmpty)
        let saved = try await C4RuntimeColdNew.make(old, stable: old.otherStable, index: 1)
        await #expect(throws: StoreIssue.operationConflict) { try await saved.journal.authorizeColdRetry(approval: saved.approval, replacing: try await c4RuntimePrevious(old, stable: old.otherStable)) }
        #expect(await saved.source.counts().1.isEmpty)
        let savedBytes = try Data(contentsOf: old.otherCopy.location), heldBytes = try Data(contentsOf: moved)
        #expect(savedBytes == f.bytes && heldBytes == f.bytes)
        await next.queue.shutdown(); await saved.queue.shutdown(); await old.cleanup()
    }
    @Test func firstConnectingRechecksProducerAndRefusalPinNeedsActualResolution() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        try await old.queue.retireLifecycle()
        let next = try await C4RuntimeColdNew.make(old), previous = try await c4RuntimePrevious(old)
        try await next.journal.authorizeColdRetry(approval: next.approval, replacing: previous)
        let receipt = try await old.receipt()
        let part = old.fixture.reference.location.appendingPathComponent(receipt.part.value)
        let moved = old.fixture.parent.appendingPathComponent("retained-after-reservation")
        try FileManager.default.moveItem(at: part, to: moved)
        let report = try await next.run()
        #expect(report.download == .failed(.storageFailure))
        #expect(await next.source.counts().1.isEmpty)
        let history = try #require(try await TaskJournalStore(library: old.fixture.library).history(for: old.batch)?.items.first(where: { $0.id == old.stable }))
        #expect(history.currentAttemptID == previous && history.attempts.count == 1)
        let owner = try await old.fixture.library.taskJournalRuntimeOwner()
        await #expect(throws: StoreIssue.writerBusy) { _ = try await old.fixture.library.reserveTaskJournalQuiescence(owner: owner) }
        try await next.journal.resolveUnconfirmedJournal() // actual unchanged DB/no new attempt, never a write retry
        try await next.queue.retireLifecycle()
        let held = try await old.fixture.library.reserveTaskJournalQuiescence(owner: owner)
        try await old.fixture.library.cancelTaskJournalQuiescence(held, owner: owner)
        #expect(try Data(contentsOf: moved) == old.fixture.bytes)
        await old.cleanup()
    }

    @Test(arguments: C4RetryPartFault.allCases, [false, true])
    func earlierPartIsReviewedAgainByColdAuthorizationAndFirstCheckpoint(fault: C4RetryPartFault, authorizedFirst: Bool) async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), earlier = try await old.receipt()
        let second = try await C4RetryNew.make(old, selection: try await old.fresh(), stopPublication: true)
        try await second.authorize(old)
        guard case .failed = try await second.run().download else { throw PR46SetupFailure.incompleteControl }
        try await second.queue.retireLifecycle()
        let next = try await C4RuntimeColdNew.make(old), previous = try await c4RuntimePrevious(old)
        if authorizedFirst {
            try await next.journal.authorizeColdRetry(approval: next.approval, replacing: previous)
            try old.disturb(earlier, fault)
            #expect(try await next.run().download == .failed(.storageFailure))
        } else {
            try old.disturb(earlier, fault)
            #expect(await c2Issue { try await next.journal.authorizeColdRetry(approval: next.approval, replacing: previous) } == .operationConflict)
        }
        let counts = await next.source.counts(), item = try await old.item()
        #expect(counts.0 == 0 && counts.1.isEmpty)
        #expect(item.currentAttemptID == previous && item.attempts.count == 2)
        if authorizedFirst {
            try await next.journal.resolveUnconfirmedJournal()
            try await next.queue.retireLifecycle()
        } else { await next.queue.shutdown() }
        await old.cleanup()
    }

    @Test func cancelledAuthorizationTaskCannotReservePromoteOrAskTheSource() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        try await old.queue.retireLifecycle()
        let next = try await C4RuntimeColdNew.make(old), previous = try await c4RuntimePrevious(old), gate = PR46Gate()
        let before = try c4Files(old.fixture.reference)
        let task = Task {
            await gate.hold()
            try await next.journal.authorizeColdRetry(approval: next.approval, replacing: previous)
        }
        await gate.ready(); task.cancel(); gate.open()
        do { try await task.value; Issue.record("Cancelled authorization unexpectedly acquired custody") }
        catch { #expect(error is CancellationError) }
        #expect(try c4Files(old.fixture.reference) == before)
        #expect(await next.source.counts().1.isEmpty)
        let owner = try await old.fixture.library.taskJournalRuntimeOwner()
        let held = try await old.fixture.library.reserveTaskJournalQuiescence(owner: owner)
        try await old.fixture.library.cancelTaskJournalQuiescence(held, owner: owner)
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func actualC2SavedPendingRegistrationOutranksOldQueueUnpublishedObservation() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        try await old.queue.retireLifecycle()
        let receipt = try await old.receipt(), f = old.fixture
        let part = f.reference.location.appendingPathComponent(receipt.part.value)
        let copy = f.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        try FileManager.default.linkItem(at: part, to: copy)
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_cold_saved_fault BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let result = try await DownloadRegistrationHandoff(library: f.library).commit(receipt.intent.operationID)
        #expect(result.state == .savedPendingRegistration)
        let next = try await C4RuntimeColdNew.make(old), previous = try await c4RuntimePrevious(old)
        await #expect(throws: StoreIssue.operationConflict) { try await next.journal.authorizeColdRetry(approval: next.approval, replacing: previous) }
        #expect(await next.source.counts().1.isEmpty)
        let partBytes = try Data(contentsOf: part), copyBytes = try Data(contentsOf: copy)
        #expect(partBytes == f.bytes && copyBytes == f.bytes)
        let review = try await DownloadRegistrationHandoff(library: f.library).localReview(forAttempt: previous)
        if case .bound(_, let local) = review { #expect(local.resolution?.state == .savedPendingRegistration) }
        else { Issue.record("Canonical saved pending fact disappeared") }
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func realCallRoutingRetiresTransparentRecordWrappersWithoutEditingLegacyFixtures() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library))
        let queue = DownloadQueue(source: f.source(), directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: C4RuntimeTransparentJournal(journal))
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        let owner = try await f.library.taskJournalRuntimeOwner()
        await #expect(throws: StoreIssue.writerBusy) { _ = try await f.library.reserveTaskJournalQuiescence(owner: owner) }
        await queue.shutdown() // real permanent seal, routed to the actual adapter
        let reservation = try await f.library.reserveTaskJournalQuiescence(owner: owner)
        try await f.library.cancelTaskJournalQuiescence(reservation, owner: owner)
        do { try await queue.start(); Issue.record("Transparent wrapper Queue restarted after retirement") }
        catch { #expect(error as? DownloadIssue == .staleAttempt) }
        await f.cleanup()
    }

}
#endif
