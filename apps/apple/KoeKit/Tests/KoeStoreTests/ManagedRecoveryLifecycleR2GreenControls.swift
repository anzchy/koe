#if os(macOS)
import Foundation
import Testing
import KoeDownload
@testable import KoeStore

private final class GreenLifecycleDirectory: @unchecked Sendable {
    private let lock = NSLock()
    private weak var value: ManagedPublicationDirectory?
    func record(_ directory: ManagedPublicationDirectory) { lock.lock(); value = directory; lock.unlock() }
    func isAlive() -> Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
}
private struct GreenLifecyclePolicy: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    var failedNames: Set<String> = []
    var releaseGate: PR46Gate? = nil
    var directory: GreenLifecycleDirectory? = nil
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        let permit = try await base.begin(c); directory?.record(permit.directory); return permit
    }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: permit) }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        let plan = try await base.prepare(c, permit: permit, material: material)
        if failedNames.contains(c.request.entry.originalName) { throw StoreIssue.storageUnavailable }
        return plan
    }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: permit, plan: plan) }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: permit, plan: plan, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: permit, plan: plan) }
    func releaseResources(_ c: ManagedDownloadContext) async {
        await base.releaseResources(c)
        if let releaseGate { await releaseGate.hold() }
    }
}
private func greenLifecycleSignal(_ stream: AsyncStream<Void>) async throws {
    try await pr46Bounded {
        for await _ in stream { return }
        throw PR46SetupFailure.incompleteControl
    }
}

@Suite(.storeExecutor) struct ManagedRecoveryLifecycleR2GreenControls {
    @Test func WholeBatchCancellationDoesNotRestoreWaitingAuthorizationAfterLocalReviewAndReleasesTerminalCapabilities() async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let directory = GreenLifecycleDirectory(), settled = AsyncStream<Void>.makeStream()
        let policy = GreenLifecyclePolicy(base: base, failedNames: [fixture.request().entry.originalName], directory: directory)
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let events = await queue.events(for: first)
            try await queue.start(); _ = try await pr46Report(events)
            try await greenLifecycleSignal(settled.stream)
            let attempt = try #require(await source.attempts().first)
            let receipt = try #require(await base.observation(for: attempt)?.receipt)
            let part = fixture.reference.location.appendingPathComponent(receipt.part.value)
            let target = fixture.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
            #expect(directory.isAlive()) // positive control: unreviewed complete part owns its capability
            await queue.cancelRemaining()
            await #expect(throws: DownloadIssue.busy) { try await queue.start() }
            #expect(await source.attempts().count == 1) // cancellation alone cannot skip the unknown result
            let traffic = await fixture.traffic.snapshot()
            let reviewed = try await queue.reconcileManaged(first)
            #expect(reviewed.state == .pendingReview && !reviewed.permitsContinuation)
            #expect(await fixture.traffic.snapshot().total == traffic.total)
            #expect(!directory.isAlive()) // no global FD thresholds: the exact owned capability was released
            #expect(await queue.managedRegistration(for: first) == reviewed) // light fact is not erased
            #expect(try await queue.reconcileManaged(first) == reviewed) // no need to reopen the released capability
            try await queue.start() // explicit command, but both original authorizations were cancelled
            #expect(await source.attempts().count == 1)
            let snapshot = await queue.snapshot()
            #expect(snapshot.items.first(where: { $0.id == first })?.state == .cancelled)
            #expect(snapshot.items.first(where: { $0.id == next })?.state == .cancelled)
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(!FileManager.default.fileExists(atPath: target.path))
            #expect(try await DownloadRegistrationHandoff(library: fixture.library).resolution(for: receipt.intent.operationID)?.registered == nil)
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func CancellationWhileCleanupAwaitsJoinsOwnerPreservesSavedWinnerAndRevokesRemainingRequests() async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let gate = PR46Gate(), cancelled = AsyncStream<Void>.makeStream(), returned = AsyncStream<Void>.makeStream()
        let policy = GreenLifecyclePolicy(base: base, releaseGate: gate)
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in
            if phase == .cancellationObserved { cancelled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let events = await queue.events(for: first)
            try await queue.start(); try await pr46Bounded { await gate.ready() }
            #expect(await queue.managedRegistration(for: first)?.permitsContinuation == true)
            #expect(await queue.report(for: first) == nil)
            let cancellation = Task {
                await queue.cancelRemaining()
                returned.continuation.yield(())
            }
            try await greenLifecycleSignal(cancelled.stream)
            #expect(await queue.report(for: first) == nil)
            #expect(await source.attempts().count == 1)
            gate.open()
            try await greenLifecycleSignal(returned.stream); await cancellation.value
            let result = try await pr46Report(events)
            #expect(result.registration?.permitsContinuation == true)
            if case .saved(let copy) = result.download { #expect(try Data(contentsOf: copy.location) == fixture.bytes) }
            else { Issue.record("Cleanup cancellation erased the complete saved winner") }
            let snapshot = await queue.snapshot()
            #expect(snapshot.items.first(where: { $0.id == first })?.state == .saved)
            #expect(snapshot.items.first(where: { $0.id == next })?.state == .cancelled)
            let local = try await queue.reconcileManaged(first)
            #expect(local.permitsContinuation)
            try await queue.start()
            #expect(await source.attempts().count == 1)
            gate.open(); await queue.shutdown(); await fixture.cleanup()
        } catch { gate.open(); await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func UnpublishedReceiptCancelledDuringCleanupRemainsBlockedUntilLocalReview() async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let gate = PR46Gate(), cancelled = AsyncStream<Void>.makeStream(), returned = AsyncStream<Void>.makeStream(), settled = AsyncStream<Void>.makeStream()
        let policy = GreenLifecyclePolicy(base: base, failedNames: [fixture.request().entry.originalName], releaseGate: gate)
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in
            if phase == .cancellationObserved { cancelled.continuation.yield(()) }
        }, asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let firstEvents = await queue.events(for: first), nextEvents = await queue.events(for: next)
            try await queue.start(); try await pr46Bounded { await gate.ready() }
            #expect(await queue.managedRegistration(for: first)?.state == .pendingReview)
            #expect(await queue.report(for: first) == nil)
            let cancellation = Task { await queue.cancelItem(first); returned.continuation.yield(()) }
            try await greenLifecycleSignal(cancelled.stream)
            gate.open(); try await greenLifecycleSignal(returned.stream); await cancellation.value
            let result = try await pr46Report(firstEvents); try await greenLifecycleSignal(settled.stream)
            #expect(result.download == .cancelled && result.registration?.state == .pendingReview)
            let attempt = try #require(await source.attempts().first)
            let receipt = try #require(await base.observation(for: attempt)?.receipt)
            let part = fixture.reference.location.appendingPathComponent(receipt.part.value)
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(await source.attempts().count == 1)
            await #expect(throws: DownloadIssue.busy) { try await queue.start() }
            let local = try await queue.reconcileManaged(first)
            #expect(local.state == .pendingReview)
            try await queue.start()
            let nextReport = try await pr46Report(nextEvents)
            #expect(nextReport.registration?.permitsContinuation == true)
            #expect(await source.attempts().count == 2)
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(!FileManager.default.fileExists(atPath: fixture.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
            gate.open(); await queue.shutdown(); await fixture.cleanup()
        } catch { gate.open(); await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func CancelledReviewedHistoryCannotBlockExplicitSkipOfALaterReviewedFailure() async throws {
        let fixture = try await PR46Fixture.make(count: 3), base = fixture.policy(), source = fixture.source()
        let settled = AsyncStream<Void>.makeStream()
        let policy = GreenLifecyclePolicy(base: base, failedNames: [fixture.request().entry.originalName, fixture.request(1).entry.originalName])
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), second = try await queue.enqueue(fixture.request(1)), third = try await queue.enqueue(fixture.request(2))
            let firstEvents = await queue.events(for: first), secondEvents = await queue.events(for: second), thirdEvents = await queue.events(for: third)
            try await queue.start(); _ = try await pr46Report(firstEvents); try await greenLifecycleSignal(settled.stream)
            await queue.cancelItem(first)
            let reviewedFirst = try await queue.reconcileManaged(first)
            #expect(reviewedFirst.state == .pendingReview)
            try await queue.start(); _ = try await pr46Report(secondEvents); try await greenLifecycleSignal(settled.stream)
            let reviewedSecond = try await queue.reconcileManaged(second)
            #expect(reviewedSecond.state == .pendingReview)
            #expect(await source.attempts().count == 2)
            try await queue.skip(second) // only THIS failed item is explicitly skipped; history must not re-block it
            let savedThird = try await pr46Report(thirdEvents)
            #expect(savedThird.registration?.permitsContinuation == true)
            #expect(await source.attempts().count == 3)
            #expect(await queue.snapshot().items.first(where: { $0.id == first })?.state == .cancelled)
            #expect(await queue.snapshot().items.first(where: { $0.id == second })?.state == .skipped)
            #expect(await queue.managedRegistration(for: first) == reviewedFirst)
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }
}
#endif
