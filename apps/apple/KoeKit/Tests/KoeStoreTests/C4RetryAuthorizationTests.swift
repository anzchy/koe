#if os(macOS)
import Foundation
import Testing
import KoeDownload
import KoeStore

@Suite(.serialized) struct C4RetryAuthorizationTests {
    @Test func noExplicitNewAuthorizationCannotSendOrMoveTheCurrentPointer() async throws {
        let old = try await C4RetryOld.make(managed: false)
        let store = TaskJournalStore(library: old.fixture.library)
        let before = try #require(try await store.history(for: old.batch))
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        let report = try await next.run() // deliberate no authorize call
        #expect(report.download == .failed(.storageFailure))
        let counts = await next.source.counts()
        #expect(counts.0 == 0 && counts.1.isEmpty)
        let after = try #require(try await store.history(for: old.batch))
        #expect(after.items.map(\.currentAttemptID) == before.items.map(\.currentAttemptID))
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func terminalOrdinaryPartialRetriesFromZeroAndPreservesTheCompletedItem() async throws {
        let old = try await C4RetryOld.make(managed: false)
        let store = TaskJournalStore(library: old.fixture.library)
        let before = try #require(try await store.history(for: old.batch))
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        let report = try await next.run()
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == old.fixture.bytes)
        let after = try #require(try await store.history(for: old.batch))
        let target = try #require(after.items.first(where: { $0.id == old.stable }))
        #expect(target.attempts.map(\.ordinal) == [1, 2])
        #expect(target.attempts[0].checkpoints.last?.effectiveBytes == 21)
        #expect(target.attempts[1].checkpoints.prefix(2).map(\.effectiveBytes) == [0, 0])
        #expect(target.attempts[1].historicalMode == .manualRetry)
        #expect(target.currentAttemptID == target.attempts[1].id)
        #expect(await next.source.counts().2 == [0])
        let otherBefore = try #require(before.items.first(where: { $0.id == old.otherStable }))
        let otherAfter = try #require(after.items.first(where: { $0.id == old.otherStable }))
        #expect(otherBefore.currentAttemptID == otherAfter.currentAttemptID)
        #expect(otherBefore.attempts[0].checkpoints == otherAfter.attempts[0].checkpoints)
        #expect(try Data(contentsOf: old.otherCopy.location) == old.fixture.bytes)
        do { try await old.queue.retry(old.runtime); Issue.record("Retired runtime item reacquired transport ownership") }
        catch { #expect(error as? DownloadIssue == .staleAttempt) }
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func receiptBackedUnpublishedPartAllowsFreshRetryWithoutPublishingOrMixingOldBytes() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let receipt = try await old.receipt(), f = old.fixture
        let part = f.reference.location.appendingPathComponent(receipt.part.value)
        let before = try Data(contentsOf: part)
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        let report = try await next.run()
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(report.registration?.state == ManagedRegistrationState.registered)
        #expect(copy.location != part)
        #expect(copy.location != f.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value))
        #expect(try Data(contentsOf: part) == before && before == f.bytes)
        #expect(!FileManager.default.fileExists(atPath: f.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        let local = try await DownloadRegistrationHandoff(library: f.library).localReview(for: receipt.intent.operationID)
        #expect(local.retainedUnpublished?.object == receipt.partObject)
        #expect(local.resolution?.state == .receiptDurable)
        let target = try #require(try await TaskJournalStore(library: f.library).history(for: old.batch)?.items.first(where: { $0.id == old.stable }))
        #expect(target.attempts.map(\.ordinal) == [1, 2])
        #expect(target.attempts[1].checkpoints.first?.effectiveBytes == 0)
        #expect(target.attempts[0].registration?.state == .receiptDurable)
        #expect(try Data(contentsOf: old.otherCopy.location) == f.bytes)
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func missingReceiptBoundPartIsUnknownAndOnlyANewPositiveReviewCanUnblock() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let receipt = try await old.receipt(), f = old.fixture
        let part = f.reference.location.appendingPathComponent(receipt.part.value), held = f.parent.appendingPathComponent("retained-old-part")
        try FileManager.default.moveItem(at: part, to: held)
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        #expect(await c2Issue { try await next.authorize(old) } == .operationConflict)
        #expect(await next.source.counts().1.isEmpty)
        try FileManager.default.moveItem(at: held, to: part)
        try await next.authorize(old) // repeat explicit authorization, re-query producer now
        let report = try await next.run()
        guard case .saved = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: part) == f.bytes)
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func producerSnapshotIsNotCachedAsAPermitBetweenAuthorizationAndFirstCheckpoint() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let receipt = try await old.receipt(), f = old.fixture
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        let store = TaskJournalStore(library: f.library)
        let pointer = try #require(try await store.history(for: old.batch)?.items.first(where: { $0.id == old.stable })?.currentAttemptID)
        let part = f.reference.location.appendingPathComponent(receipt.part.value), held = f.parent.appendingPathComponent("retained-after-authorization")
        try FileManager.default.moveItem(at: part, to: held)
        let report = try await next.run()
        #expect(report.download == .failed(.storageFailure))
        #expect(await next.source.counts().1.isEmpty)
        #expect(try await store.history(for: old.batch)?.items.first(where: { $0.id == old.stable })?.currentAttemptID == pointer)
        #expect(try Data(contentsOf: held) == f.bytes)
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func activeOwnerAndUnreturnedJournalAcknowledgementRejectAuthorization() async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID(), gate = PR46Gate()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4RetrySource(f, selections: f.choices, partialNames: [f.choices[0].entry.originalName])
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: C4RetryHeldWrite(journal, gate))
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime), start = Task { try await queue.start() }
        await gate.ready()
        let refreshed = try await f.listing.refresh()
        let selection = try await f.listing.prepareSelection(refreshed.snapshot.entries[0])
        let freshJournal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let newQueue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.audio), clock: PR46Clock(), lifecycleJournal: freshJournal)
        _ = try await newQueue.enqueue(.init(session: selection.session, entry: selection.entry, candidate: selection.candidate, forceDownload: selection.forceDownload))
        let item = try #require(await newQueue.snapshot().items.first)
        let approval = try TaskJournalQueueApproval(queued: item, selection: selection, stableItemID: stable, mode: .manualRetry)
        do { try await freshJournal.authorizeRetry(from: queue, item: runtime, approval: approval); Issue.record("Active owner was treated as terminal") }
        catch { #expect(error as? DownloadIssue == .busy) }
        gate.open(); try await start.value
        _ = try await c4DurableFinished(stream)
        #expect(await source.counts().1.count == 1)
        await newQueue.shutdown(); await queue.shutdown(); await f.cleanup()
    }

    @Test func differentFreshTargetCannotBorrowTheOldStableIdentity() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let next = try await C4RetryNew.make(old, selection: try await old.fresh(1))
        #expect(await c2Issue { try await next.authorize(old) } == .operationConflict)
        #expect(await next.source.counts().0 == 0)
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func changedLiveSessionOrIncompleteListStillFailsThroughTheExistingP1Verifier() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let receipt = try await old.receipt(), f = old.fixture
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await next.authorize(old)
        await f.traffic.disconnect() // actual supplied SessionProviding/list contracts now fail
        let report = try await next.run()
        if case .saved = report.download { Issue.record("Failed live re-verification sent a download") }
        #expect(await next.source.counts().1.isEmpty)
        #expect(try Data(contentsOf: f.reference.location.appendingPathComponent(receipt.part.value)) == f.bytes)
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func managedPartialNeedsThePositiveNoReceiptProducerBeforeItCanRetry() async throws {
        let old = try await C4RetryOld.make(managed: true)
        let next = try await C4RetryNew.make(old, selection: try await old.fresh())
        let issue = await c2Issue { try await next.authorize(old) }
        #expect(issue == nil) // genuine conservative refusal RED, pending shared producer fact
        if issue == nil {
            let report = try await next.run()
            guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
            #expect(try Data(contentsOf: copy.location) == old.fixture.bytes)
            #expect(await next.source.counts().2 == [0])
            let history = try #require(try await TaskJournalStore(library: old.fixture.library).history(for: old.batch)?.items.first(where: { $0.id == old.stable }))
            #expect(history.attempts.map(\.ordinal) == [1, 2])
            #expect(history.attempts[0].checkpoints.last?.effectiveBytes == 21)
            #expect(history.attempts[1].checkpoints.first?.effectiveBytes == 0)
        } else {
            #expect(await next.source.counts().1.isEmpty)
        }
        await next.queue.shutdown(); await old.cleanup()
    }

    @Test func reopeningHistoryDoesNotRecreateBindingsOrSendRequests() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture
        let traffic = await f.traffic.snapshot(), counts = await old.source.counts()
        await old.queue.shutdown(); await f.library.close()
        let reopened = try await KoeLibrary.open(.openExisting(f.reference))
        let history = try #require(try await TaskJournalStore(library: reopened).history(for: old.batch))
        #expect(history.items.count == 2)
        #expect(await f.traffic.snapshot() == traffic)
        #expect(await old.source.counts().1 == counts.1)
        await reopened.close(); await f.cleanup()
    }
}
#endif
