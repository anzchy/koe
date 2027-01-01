#if os(macOS)
import Foundation
import Darwin
import Testing
import GRDB
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

@Suite(.serialized, .storeExecutor) struct C4RetryAuthorizationTests {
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
        try await next.queue.retireLifecycle() // shutdown() alone would hide a refused retirement
        #expect(await c4Occupancy(f.library) == nil)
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

    // Expectation fixed by ticket 39: an established unpublished part must not
    // block a fresh explicit selection when the inventory is the persistent one.
    private func choose(_ listing: RecordingListing, _ entry: RecordingEntry) async -> (ListingSelection?, ListingFailure?) {
        do { return (try await listing.prepareSelection(entry), nil) }
        catch { return (nil, error as? ListingFailure) }
    }
    private func partials(_ fixture: PR46Fixture) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: fixture.audio, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(".partial-") { found[file.lastPathComponent] = try Data(contentsOf: file) }
        return found
    }

    @Test func retainedPartAllowsExplicitRetryThroughThePersistentInventory() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let receipt = try await old.receipt(), f = old.fixture, before = try partials(f)
        #expect(before.count == 1)
        let (selection, refusal) = await choose(try await old.persistentListing(), f.choices[0].entry)
        #expect(refusal == nil && selection != nil)
        if let selection {
            #expect(selection.candidate == CandidateMatch.none && selection.downloadRequired)
            let next = try await C4RetryNew.make(old, selection: selection)
            try await next.authorize(old)
            let report = try await next.run()
            guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
            #expect(report.registration?.state == ManagedRegistrationState.registered)
            #expect(try Data(contentsOf: copy.location) == f.bytes)
            #expect(await next.source.counts().2 == [0])
            #expect(try await DownloadRegistrationHandoff(library: f.library).localReview(for: receipt.intent.operationID).retainedUnpublished?.object == receipt.partObject)
            await next.queue.shutdown()
        }
        let after = try partials(f)
        for (name, bytes) in before { #expect(after[name] == bytes) }
        await old.cleanup()
    }

    @Test func earlierRetainedPartsOfTheSameItemDoNotBlockALaterExplicitRetry() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture
        let second = try await C4RetryNew.make(old, selection: try await old.fresh(), stopPublication: true)
        try await second.authorize(old)
        guard case .failed = try await second.run().download else { throw PR46SetupFailure.incompleteControl }
        let before = try partials(f)
        #expect(before.count == 2)
        let (selection, refusal) = await choose(try await old.persistentListing(), f.choices[0].entry)
        #expect(refusal == nil && selection != nil)
        if let selection {
            let third = try await C4RetryNew.make(old, selection: selection)
            try await third.authorize(after: second)
            guard case .saved = try await third.run().download else { throw PR46SetupFailure.incompleteControl }
            let item = try #require(try await TaskJournalStore(library: f.library).history(for: old.batch)?.items.first(where: { $0.id == old.stable }))
            #expect(item.attempts.map(\.ordinal) == [1, 2, 3])
            await third.queue.shutdown()
        }
        let after = try partials(f)
        for (name, bytes) in before { #expect(after[name] == bytes) }
        await second.queue.shutdown(); await old.cleanup()
    }

    @Test func persistentInventoryStillRefusesUnprovenOrForeignUnsettledWork() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true)
        let receipt = try await old.receipt(), f = old.fixture, current = try await old.currentAttempt()
        let entry = f.choices[0].entry, serial = f.choices[0].source
        func refuses(_ inventory: LibraryCandidateInventory) async -> Bool {
            do { _ = try await inventory.copies(for: entry, source: serial); return false }
            catch { return error as? LibraryCandidateIssue == .needsRevalidation }
        }
        #expect(await refuses(LibraryCandidateInventory(library: f.library))) // C3 default is unchanged
        #expect(await refuses(c4RetryInventory(library: f.library, batch: old.batch, item: old.otherStable, replacing: current)))
        #expect(await refuses(c4RetryInventory(library: f.library, batch: old.batch, item: old.stable, replacing: AttemptID())))
        #expect(await refuses(c4RetryInventory(library: f.library, batch: BatchID(), item: old.stable, replacing: current)))
        let part = f.reference.location.appendingPathComponent(receipt.part.value), held = f.parent.appendingPathComponent("retained-inventory-part")
        try FileManager.default.moveItem(at: part, to: held)
        #expect(await refuses(c4RetryInventory(library: f.library, batch: old.batch, item: old.stable, replacing: current)))
        try FileManager.default.moveItem(at: held, to: part)

        // Same target metadata, but a receipt this journal item never owned.
        let intent = f.intent("pr46-1"), name = UUID().uuidString.lowercased()
        #expect(intent.source.originalName == entry.originalName)
        let foreign = f.audio.appendingPathComponent(".partial-" + name)
        try f.bytes.write(to: foreign, options: .withoutOverwriting)
        var object = stat()
        guard lstat(foreign.path, &object) == 0 else { throw PR46SetupFailure.incompleteControl }
        let copy = LibraryCopy(id: CopyID(), relativePath: try ManagedRelativePath("audio/" + name + ".ogg"), byteCount: receipt.proposedCopy.byteCount,
                               sha256: receipt.proposedCopy.sha256, evidence: .p1StrictOgg)
        let handoff = DownloadRegistrationHandoff(library: f.library)
        try await handoff.persistIntent(intent)
        try await handoff.persistValidatedReceipt(.init(intent: intent, part: try ManagedRelativePath("audio/.partial-" + name), proposedCopy: copy,
            partObject: .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)), disposition: .publishNew))
        #expect(await refuses(c4RetryInventory(library: f.library, batch: old.batch, item: old.stable, replacing: current)))
        #expect(try Data(contentsOf: foreign) == f.bytes && Data(contentsOf: part) == f.bytes)
        await old.cleanup()
    }

    private func refuses(_ inventory: LibraryCandidateInventory, _ old: C4RetryOld) async -> Bool {
        let choice = old.fixture.choices[0]
        do { _ = try await inventory.copies(for: choice.entry, source: choice.source); return false }
        catch { return error as? LibraryCandidateIssue == .needsRevalidation }
    }
    private func scoped(_ old: C4RetryOld, _ replacing: AttemptID) -> LibraryCandidateInventory {
        c4RetryInventory(library: old.fixture.library, batch: old.batch, item: old.stable, replacing: replacing)
    }

    @Test func registeredReplacementNeverExcusesAnEarlierRetainedPart() async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), f = old.fixture
        let first = try await old.currentAttempt(), before = try partials(f)
        let second = try await C4RetryNew.make(old, selection: try await old.fresh())
        try await second.authorize(old)
        guard case .saved(let copy) = try await second.run().download else { throw PR46SetupFailure.incompleteControl }
        let registered = try await old.currentAttempt()
        #expect(registered != first)
        #expect(await refuses(scoped(old, registered), old))
        #expect(await refuses(scoped(old, first), old))
        // Losing the registered copy must not reopen the finished item either.
        try FileManager.default.moveItem(at: copy.location, to: f.parent.appendingPathComponent("registered-copy-kept.ogg"))
        #expect(await refuses(scoped(old, registered), old))
        let after = try partials(f)
        for (name, bytes) in before { #expect(after[name] == bytes) }
        await second.queue.shutdown(); await old.cleanup()
    }

    @Test(arguments: C4RetryPartFault.allCases, [false, true])
    func earlierPartIsReviewedAgainByWarmAuthorizationAndFirstCheckpoint(fault: C4RetryPartFault, authorizedFirst: Bool) async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: true), earlier = try await old.receipt()
        let second = try await C4RetryNew.make(old, selection: try await old.fresh(), stopPublication: true)
        try await second.authorize(old)
        guard case .failed = try await second.run().download else { throw PR46SetupFailure.incompleteControl }
        let previous = try await old.currentAttempt()
        let (selection, _) = await choose(try await old.persistentListing(), old.fixture.choices[0].entry)
        let third = try await C4RetryNew.make(old, selection: try #require(selection))
        if authorizedFirst {
            try await third.authorize(after: second)
            try old.disturb(earlier, fault)
            #expect(try await third.run().download == .failed(.storageFailure))
        } else {
            try old.disturb(earlier, fault)
            #expect(await c2Issue { try await third.authorize(after: second) } == .operationConflict)
        }
        let counts = await third.source.counts(), item = try await old.item()
        #expect(counts.0 == 0 && counts.1.isEmpty)
        #expect(item.currentAttemptID == previous && item.attempts.count == 2)
        try await third.queue.retireLifecycle(); try await second.queue.retireLifecycle()
        #expect(await c4Occupancy(old.fixture.library) == nil)
        await third.queue.shutdown(); await second.queue.shutdown(); await old.cleanup()
    }

    @Test func reconciledReceiptlessAttemptRetriesFromZeroThroughThePersistentInventory() async throws {
        let old = try await C4RetryOld.make(managed: true), f = old.fixture, attempt = try await old.currentAttempt()
        let settled = try await DownloadRegistrationHandoff(library: f.library).reconcile()
        #expect(settled.first(where: { $0.attemptID == attempt })?.state == .pendingReview)
        #expect(await refuses(LibraryCandidateInventory(library: f.library), old)) // C3 default is unchanged
        let (selection, refusal) = await choose(try await old.persistentListing(), f.choices[0].entry)
        #expect(refusal == nil && selection != nil)
        if let selection {
            let next = try await C4RetryNew.make(old, selection: selection)
            try await next.authorize(old)
            guard case .saved(let copy) = try await next.run().download else { throw PR46SetupFailure.incompleteControl }
            #expect(try Data(contentsOf: copy.location) == f.bytes)
            #expect(await next.source.counts().2 == [0])
            let item = try await old.item()
            #expect(item.attempts.map(\.ordinal) == [1, 2])
            #expect(item.attempts[0].checkpoints.last?.effectiveBytes == 21)
            await next.queue.shutdown()
        }
        await old.cleanup()
    }

    @Test(arguments: [false, true])
    func sameItemSavedOrPublishedWorkStillRefusesThePersistentRetry(receipted: Bool) async throws {
        let old = try await C4RetryOld.make(managed: true, knownPart: receipted), f = old.fixture
        let attempt = try await old.currentAttempt(), inventory = scoped(old, attempt)
        #expect(await !refuses(inventory, old)) // the same item before either fault
        if receipted {
            let receipt = try await old.receipt()
            try old.disturb(receipt, .published)
            #expect(await refuses(inventory, old))
            try FileManager.default.removeItem(at: f.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value))
            #expect(await !refuses(inventory, old))
        }
        try c4Database(f.reference) { db in
            try db.execute(sql: "UPDATE download_registration_handoffs SET state='savedPendingRegistration' WHERE attempt_id=?",
                           arguments: [attempt.rawValue.uuidString.lowercased()])
        }
        #expect(await refuses(inventory, old))
        await old.cleanup()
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
