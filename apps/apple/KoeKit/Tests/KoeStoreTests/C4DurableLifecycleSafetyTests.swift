#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeStore

private actor C4LifecyclePhaseGate: DownloadLifecycleJournal {
    let base: TaskJournalDownloadJournal
    let phase: DownloadLifecyclePhase
    let gate: PR46Gate
    private var held = false
    init(_ base: TaskJournalDownloadJournal, phase: DownloadLifecyclePhase, gate: PR46Gate) {
        self.base = base; self.phase = phase; self.gate = gate
    }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        try await base.record(checkpoint)
        if checkpoint.phase == phase, !held { held = true; await gate.hold() }
    }
}

private actor C4LifecycleLostCommit: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    private var commits = 0, lookups = 0
    init(_ base: DownloadRegistrationPolicy) { self.base = base }
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: p) }
    func prepare(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, material m: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: p, material: m) }
    func validatePublication(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: p, plan: v) }
    func commit(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        commits += 1
        _ = try await base.commit(c, permit: p, plan: v, copy: copy) // actual durable C2 commit
        throw StoreIssue.storageUnavailable // only its return is lost
    }
    func lookup(_ c: ManagedDownloadContext, permit p: ManagedDownloadPermit, plan v: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        lookups += 1; return try await base.lookup(c, permit: p, plan: v)
    }
    func releaseResources(_ c: ManagedDownloadContext) async { await base.releaseResources(c) }
    func counts() -> [Int] { [commits, lookups] }
}

private func c4LifecyclePolicy(_ f: PR46Fixture, _ batch: BatchID) -> DownloadRegistrationPolicy {
    .init(library: f.library, selections: f.choices, sessions: f.sessions, lists: f.listing, batchID: batch)
}

@Suite(.serialized, .storeExecutor) struct C4DurableLifecycleSafetyTests {
    @Test func validatingTransactionFailureCannotPublishOrRequestASuccessor() async throws {
        let f = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: c4LifecyclePolicy(f, batch), lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_validation_fault BEFORE INSERT ON c4_task_checkpoints WHEN NEW.phase='validating' BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        #expect(report.download == .failed(.storageFailure))
        #expect(try c4Count(f.reference, "SELECT count(*) FROM registration_operations") == 0)
        #expect(try c4Count(f.reference, "SELECT count(*) FROM download_registration_handoffs WHERE receipt_json IS NOT NULL") == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.reference.location.appendingPathComponent("audio").path).isEmpty)
        #expect(await source.traffic().attempts.count == 1)
        #expect(try await store.history(for: batch)?.items.first?.attempts.first?.registration?.state == .intended)
        await queue.shutdown(); await f.cleanup()
    }

    @Test func terminalJournalFaultPreservesRegisteredCopyAndPausesAutomaticSuccessor() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID(), stable = [ItemID(), ItemID()]
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable[0], bytes: f.bytes)
        let settled = AsyncStream<Bool?>.makeStream(), gate = PR46Gate()
        defer { settled.continuation.finish() }
        let probe = DownloadPublicationProbe(asynchronous: { phase, context in
            if phase == .queueSettled { settled.continuation.yield(context.automaticContinuationPlanned); await gate.hold() }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), publicationProbe: probe, managedPolicy: c4LifecyclePolicy(f, batch), lifecycleJournal: journal)
        let first = try await queue.enqueue(f.request(0)); _ = try await queue.enqueue(f.request(1))
        let snapshot = await queue.snapshot()
        let approvals = try snapshot.items.enumerated().map { try TaskJournalQueueApproval(queued: $0.element, selection: f.choices[$0.offset], stableItemID: stable[$0.offset]) }
        try await journal.approve(approvals)
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_terminal_fault BEFORE INSERT ON c4_task_checkpoints WHEN NEW.phase='settled' BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let stream = await queue.events(for: first)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        var iterator = settled.stream.makeAsyncIterator()
        let witnessed: Bool? = try #require(await iterator.next())
        let planned: Bool = try #require(witnessed)
        #expect(planned == false)
        #expect(report.registration?.state == ManagedRegistrationState.registered)
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        #expect(await queue.failureHistory(for: first).contains(.storageFailure))
        let history = try #require(try await store.history(for: batch))
        #expect(history.items[0].attempts[0].reopenState == .registered)
        #expect(history.items[0].attempts[0].checkpoints.last?.phase == .commitUnknown)
        #expect(history.items[1].attempts.isEmpty)
        #expect(await source.traffic().attempts.count == 1)
        await queue.cancelRemaining(); gate.open()
        await queue.shutdown(); await f.cleanup()
    }

    @Test func cancellationJoiningDurablePublishingCannotEraseTheC2RegisteredResult() async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID(), gate = PR46Gate()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let held = C4LifecyclePhaseGate(journal, phase: .publishing, gate: gate)
        let cancellation = AsyncStream<Void>.makeStream()
        defer { cancellation.continuation.finish() }
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in if phase == .cancellationObserved { cancellation.continuation.yield(()) } })
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), publicationProbe: probe, managedPolicy: c4LifecyclePolicy(f, batch), lifecycleJournal: held)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime), start = Task { try await queue.start() }
        await gate.ready()
        #expect(try c4Count(f.reference, "SELECT count(*) FROM download_registration_handoffs WHERE state='receiptDurable'") == 1)
        let cancel = Task { await queue.cancelRemaining() }
        var iterator = cancellation.stream.makeAsyncIterator()
        let observed = await iterator.next(); #expect(observed != nil)
        gate.open(); try await start.value; await cancel.value
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(report.registration?.state == .registered)
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        let history = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(history.reopenState == .registered)
        #expect(history.checkpoints.contains { $0.phase == .cancelRequested })
        await queue.shutdown(); await f.cleanup()
    }

    @Test func lostCommitReturnUsesRealC2LookupWithoutRepeatingTheCommit() async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let policy = C4LifecycleLostCommit(c4LifecyclePolicy(f, batch))
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
        #expect(report.registration?.state == .registered)
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        #expect(await policy.counts() == [1, 1])
        #expect(try c4Count(f.reference, "SELECT count(*) FROM registration_operations") == 1)
        let history = try #require(try await store.history(for: batch)?.items.first?.attempts.first)
        #expect(history.reopenState == .registered && history.checkpoints.last?.phase == .settled)
        #expect(history.checkpoints.contains { $0.phase == .commitUnknown })
        await queue.shutdown(); await f.cleanup()
    }

    @Test func cancelledReceivingAcknowledgementCannotStartAReaderOrPublish() async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID(), gate = PR46Gate()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let cancellation = AsyncStream<Void>.makeStream()
        defer { cancellation.continuation.finish() }
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in if phase == .cancellationObserved { cancellation.continuation.yield(()) } })
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), publicationProbe: probe,
            lifecycleJournal: C4LifecyclePhaseGate(journal, phase: .receiving, gate: gate))
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        let stream = await queue.events(for: runtime), start = Task { try await queue.start() }
        await gate.ready()
        let cancel = Task { await queue.cancelRemaining() }
        var iterator = cancellation.stream.makeAsyncIterator()
        let observed = await iterator.next(); #expect(observed != nil)
        gate.open(); try await start.value; await cancel.value
        #expect(try await c4DurableFinished(stream).download == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.reference.location.appendingPathComponent("audio").path).isEmpty)
        #expect(await source.traffic().attempts.count == 1)
        let history = try #require(try await TaskJournalStore(library: f.library).history(for: batch)?.items.first?.attempts.first)
        #expect(history.checkpoints.last?.phase == .settled)
        #expect(history.checkpoints.last?.issue == .cancelled)
        await queue.shutdown(); await f.cleanup()
    }

    @Test func switchedTargetSurvivesTheOldReceiversLateDurableAcknowledgement() async throws {
        let f = try await PR46Fixture.make(), batch = BatchID(), stable = [ItemID(), ItemID()], gate = PR46Gate()
        let store = TaskJournalStore(library: f.library), journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let cancellation = AsyncStream<Void>.makeStream()
        defer { cancellation.continuation.finish() }
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in if phase == .cancellationObserved { cancellation.continuation.yield(()) } })
        let source = PR46Source(bytes: f.bytes, traffic: f.traffic)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), publicationProbe: probe,
            lifecycleJournal: C4LifecyclePhaseGate(journal, phase: .receiving, gate: gate))
        let first = try await queue.enqueue(f.request(0)), target = try await queue.enqueue(f.request(1))
        let snapshot = await queue.snapshot()
        try await journal.approve(try snapshot.items.enumerated().map { try TaskJournalQueueApproval(queued: $0.element, selection: f.choices[$0.offset], stableItemID: stable[$0.offset]) })
        let oldStream = await queue.events(for: first), targetStream = await queue.events(for: target)
        let start = Task { try await queue.start() }
        await gate.ready()
        let switching = Task { try await queue.switchImmediately(to: target, confirmed: true) }
        var iterator = cancellation.stream.makeAsyncIterator()
        let observed = await iterator.next(); #expect(observed != nil)
        gate.open(); try await start.value
        #expect(try await switching.value)
        #expect(try await c4DurableFinished(oldStream).download == .cancelled)
        let saved = try await c4DurableFinished(targetStream)
        guard case .saved(let copy) = saved.download else { throw PR46SetupFailure.incompleteControl }
        #expect(try Data(contentsOf: copy.location) == f.bytes)
        let attempts = await source.attempts()
        #expect(attempts.count == 2 && Set(attempts).count == 2)
        let history = try #require(try await store.history(for: batch))
        #expect(history.items[0].attempts[0].id.rawValue == attempts[0])
        #expect(history.items[1].attempts[0].id.rawValue == attempts[1])
        #expect(history.items[0].attempts[0].checkpoints.last?.issue == .cancelled)
        #expect(history.items[1].attempts[0].checkpoints.last?.effectiveBytes == UInt64(f.bytes.count))
        await queue.shutdown(); await f.cleanup()
    }
    @Test func publishingJournalFaultRetainsTheActualReceiptBoundUnpublishedPart() async throws {
        let f = try await PR46Fixture.make(count: 1), batch = BatchID(), stable = ItemID()
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: f.library), batchID: batch)
        let policy = c4LifecyclePolicy(f, batch)
        let source = C4DurableSource(root: f.reference, stableItem: stable, bytes: f.bytes)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: f.reference.location.appendingPathComponent("audio")), clock: PR46Clock(), managedPolicy: policy, lifecycleJournal: journal)
        let runtime = try await queue.enqueue(f.request())
        try await journal.approve([try await c4DurableApproval(queue, fixture: f, stable: stable)])
        try c4Database(f.reference) { db in try db.execute(sql: "CREATE TRIGGER c4_publishing_fault BEFORE INSERT ON c4_task_checkpoints WHEN NEW.phase='publishing' BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        let stream = await queue.events(for: runtime)
        try await queue.start()
        let report = try await c4DurableFinished(stream)
        #expect(report.download == .failed(.storageFailure))
        let attempt = try #require(await source.traffic().attempts.first)
        let receipt = try #require(await policy.observation(for: attempt)?.receipt)
        let handoff = DownloadRegistrationHandoff(library: f.library)
        let before = try c4Files(f.reference, includingModificationDates: true)
        let local = try await handoff.localReview(for: receipt.intent.operationID)
        #expect(local.resolution?.state == .receiptDurable)
        #expect(local.retainedUnpublished?.part == receipt.part)
        #expect(local.retainedUnpublished?.object == receipt.partObject)
        #expect(try Data(contentsOf: f.reference.location.appendingPathComponent(receipt.part.value)) == f.bytes)
        #expect(!FileManager.default.fileExists(atPath: f.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        #expect(try c4Count(f.reference, "SELECT count(*) FROM registration_operations") == 0)
        #expect(try c4Files(f.reference, includingModificationDates: true) == before)
        await queue.shutdown(); await f.cleanup()
    }

}
#endif
