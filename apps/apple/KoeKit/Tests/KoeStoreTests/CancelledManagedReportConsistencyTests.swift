#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeProtocol
@testable import KoeStore

enum CancelledManagedReportOrder: String, CaseIterable, Sendable {
    case cancelItemBeforeReview, reviewBeforeCancelItem, cancelRemainingBeforeReview
}
enum CancelledManagedActiveBoundary: String, CaseIterable, Sendable { case prepare, cleanup }

// Only fault/order injection after ACTUAL durable prepare; no publication,
// registration, cancellation or report projection is implemented by this adapter.
private struct CancelledReportPolicy: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    let failedName: String
    var prepareGate: PR46Gate? = nil
    var releaseGate: PR46Gate? = nil
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: permit) }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        let plan = try await base.prepare(c, permit: permit, material: material)
        if c.request.entry.originalName == failedName {
            if let prepareGate { await prepareGate.hold() }
            throw StoreIssue.storageUnavailable
        }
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
private struct CancelledReportReceiptEvidence: Equatable, Sendable {
    let json: Data
    let checksum: String
}
private func cancelledReportReceipt(_ fixture: PR46Fixture, operation: OperationID) async throws -> CancelledReportReceiptEvidence {
    let key: String = operation.rawValue.uuidString.lowercased()
    return try await fixture.library.withValidatedDatabase { database in
        try database.validatedRead { connection in
            let sql: String = "SELECT receipt_json,receipt_checksum FROM download_registration_handoffs WHERE operation_id=?"
            guard let row = try Row.fetchOne(connection, sql: sql, arguments: [key]) else { throw PR46SetupFailure.incompleteControl }
            let json: Data? = row["receipt_json"]
            let checksum: String? = row["receipt_checksum"]
            guard let json, let checksum else { throw PR46SetupFailure.incompleteControl }
            return CancelledReportReceiptEvidence(json: json, checksum: checksum)
        }
    }
}
private func cancelledReportSignal(_ stream: AsyncStream<Void>) async throws {
    try await pr46Bounded {
        for await _ in stream { return }
        throw PR46SetupFailure.incompleteControl
    }
}
private func firstCancelledUpdates(_ stream: AsyncStream<DownloadQueueEvent>, ids: Set<UUID>) async throws -> [UUID: DownloadReport] {
    // Subscribe BEFORE the cancellation command, then take the FIRST cancellation
    // report for each owned ID. Never choose a convenient later reconciliation event.
    try await pr46Bounded {
        var reports: [UUID: DownloadReport] = [:]
        for await event in stream {
            if case .report(let id, let report) = event, ids.contains(id), report.download == .cancelled {
                if reports[id] == nil { reports[id] = report }
                if reports.count == ids.count { return reports }
            }
        }
        throw PR46SetupFailure.incompleteControl
    }
}
private func unchangedCancelledMaterial(_ fixture: PR46Fixture, receipt: DownloadPublicationReceipt,
                                        evidence: CancelledReportReceiptEvidence) async throws {
    let part = fixture.reference.location.appendingPathComponent(receipt.part.value)
    let target = fixture.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
    #expect(try Data(contentsOf: part) == fixture.bytes)
    #expect(try await cancelledReportReceipt(fixture, operation: receipt.intent.operationID) == evidence)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try await DownloadRegistrationHandoff(library: fixture.library).resolution(for: receipt.intent.operationID)?.registered == nil)
}

@Suite(.storeExecutor) struct CancelledManagedReportConsistencyTests {
    @Test(arguments: CancelledManagedReportOrder.allCases)
    func M1CancelledFailedReceiptPreservesActualAcknowledgementInPublicReportAndFirstUpdate(order: CancelledManagedReportOrder) async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let settled = AsyncStream<Void>.makeStream()
        let policy = CancelledReportPolicy(base: base, failedName: fixture.request().entry.originalName)
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let events = await queue.events(for: first)
            try await queue.start(); let failed = try await pr46Report(events)
            try await cancelledReportSignal(settled.stream) // failed owner has actually retired
            let attempt = try #require(await source.attempts().first)
            let receipt = try #require(await base.observation(for: attempt)?.receipt)
            let evidence = try await cancelledReportReceipt(fixture, operation: receipt.intent.operationID)
            let actual = try #require(await queue.managedRegistration(for: first))
            #expect(actual.state == .pendingReview && !actual.permitsContinuation)
            #expect(await queue.snapshot().items.first(where: { $0.id == first })?.state == .failed)
            if case .failed = failed.download {} else { Issue.record("Expected the real post-receipt preparation failure") }
            #expect(failed.registration == actual)
            #expect(await queue.report(for: first)?.registration == actual)
            #expect(await queue.managedRegistration(for: next) == nil)
            try await unchangedCancelledMaterial(fixture, receipt: receipt, evidence: evidence)
            if order == .reviewBeforeCancelItem {
                let traffic = await fixture.traffic.snapshot()
                let local = try await queue.reconcileManaged(first)
                #expect(local == actual)
                #expect(await queue.report(for: first)?.registration == local)
                #expect(await fixture.traffic.snapshot().total == traffic.total)
            }
            let updates = await queue.updates()
            if order == .cancelRemainingBeforeReview { await queue.cancelRemaining() }
            else { await queue.cancelItem(first) }
            let ids: Set<UUID> = order == .cancelRemainingBeforeReview ? [first, next] : [first]
            let cancellationUpdates = try await firstCancelledUpdates(updates, ids: ids)
            let afterCancel = try #require(await queue.managedRegistration(for: first))
            #expect(afterCancel == actual) // light durable fact itself was not cancelled away
            #expect(await queue.report(for: first)?.download == .cancelled)
            #expect(await queue.report(for: first)?.registration == afterCancel) // independent current report projection
            #expect(cancellationUpdates[first]?.registration == afterCancel) // FIRST emitted cancellation report
            if order == .cancelRemainingBeforeReview {
                #expect(await queue.report(for: next)?.download == .cancelled)
                #expect(await queue.report(for: next)?.registration == nil)
                #expect(cancellationUpdates[next]?.registration == nil)
                #expect(await queue.snapshot().items.first(where: { $0.id == next })?.state == .cancelled)
            } else {
                #expect(await queue.report(for: next) == nil)
                #expect(await queue.snapshot().items.first(where: { $0.id == next })?.state == .waiting)
            }
            let traffic = await fixture.traffic.snapshot()
            let local = try await queue.reconcileManaged(first)
            #expect(local == actual && local.state == .pendingReview)
            #expect(await queue.report(for: first)?.registration == local) // consistent AFTER local-only review too
            #expect(await queue.managedRegistration(for: first) == local)
            #expect(await fixture.traffic.snapshot().total == traffic.total)
            #expect(await fixture.traffic.snapshot().postBeginTotal == 0)
            #expect(await source.attempts().count == 1)
            try await unchangedCancelledMaterial(fixture, receipt: receipt, evidence: evidence)
            #expect(await queue.snapshot().items.first(where: { $0.id == first })?.state == .cancelled)
            // No start/retry is requested by this test: pending/wholebatch
            // cancellation never authorizes a request or a formal publication.
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test(arguments: [false, true])
    func NeverStartedP1AndManagedWaitingItemsEmitNilRegistrationPositiveControl(policyEnabled: Bool) async throws {
        let fixture = try await PR46Fixture.make(), source = fixture.source()
        let policy: (any ManagedDownloadPolicy)? = policyEnabled ? fixture.policy() : nil
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let updates = await queue.updates()
            let traffic = await fixture.traffic.snapshot()
            await queue.cancelRemaining()
            let reports = try await firstCancelledUpdates(updates, ids: [first, next])
            #expect(await fixture.traffic.snapshot().total == traffic.total)
            for id in [first, next] {
                #expect(await queue.report(for: id)?.download == .cancelled)
                #expect(await queue.report(for: id)?.registration == nil)
                #expect(reports[id]?.registration == nil)
                #expect(await queue.managedRegistration(for: id) == nil)
            }
            #expect(await source.attempts().isEmpty)
            #expect(await fixture.traffic.snapshot().postBeginTotal == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.audio.path).isEmpty)
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func P1ActiveReceptionCancellationAlsoKeepsRegistrationNilAndCleansOnlyItsIncompletePart() async throws {
        let fixture = try await PR46Fixture.make(), source = fixture.source(automatic: false)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio))
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let events = await queue.events(for: first), bytes = await queue.events(for: first)
            try await queue.start(); let attempt = try #require(await source.attempts().first)
            await source.send(try pr46Wire(fixture.bytes), attempt: attempt)
            try await pr46WaitBytes(bytes, target: UInt64(fixture.bytes.count)) // complete bytes, window NOT ended; P1 still owns an unpublished part
            let updates = await queue.updates()
            let traffic = await fixture.traffic.snapshot()
            await queue.cancelRemaining()
            let reports = try await firstCancelledUpdates(updates, ids: [first, next])
            #expect(await fixture.traffic.snapshot().total == traffic.total)
            let final = try await pr46Report(events)
            #expect(final.download == .cancelled && final.registration == nil)
            for id in [first, next] {
                #expect(await queue.report(for: id)?.registration == nil)
                #expect(reports[id]?.registration == nil)
                #expect(await queue.managedRegistration(for: id) == nil)
            }
            #expect(await source.attempts().count == 1)
            #expect(await fixture.traffic.snapshot().postBeginTotal == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.audio.path).isEmpty)
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test(arguments: CancelledManagedActiveBoundary.allCases)
    func ActivePrepareAndCleanupCancellationAlreadyPreserveReceiptAcknowledgementPositiveControl(boundary: CancelledManagedActiveBoundary) async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let gate = PR46Gate(), cancelled = AsyncStream<Void>.makeStream(), returned = AsyncStream<Void>.makeStream()
        let policy = CancelledReportPolicy(base: base, failedName: fixture.request().entry.originalName,
                                           prepareGate: boundary == .prepare ? gate : nil,
                                           releaseGate: boundary == .cleanup ? gate : nil)
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in
            if phase == .cancellationObserved { cancelled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let events = await queue.events(for: first), updates = await queue.updates()
            try await queue.start(); try await pr46Bounded { await gate.ready() }
            let attempt = try #require(await source.attempts().first)
            let receipt = try #require(await base.observation(for: attempt)?.receipt)
            let evidence = try await cancelledReportReceipt(fixture, operation: receipt.intent.operationID)
            #expect(await queue.report(for: first) == nil)
            let cancellation = Task { await queue.cancelItem(first); returned.continuation.yield(()) }
            try await cancelledReportSignal(cancelled.stream)
            gate.open(); try await cancelledReportSignal(returned.stream); await cancellation.value
            let final = try await pr46Report(events)
            let reports = try await firstCancelledUpdates(updates, ids: [first])
            let actual = try #require(await queue.managedRegistration(for: first))
            #expect(actual.state == .pendingReview && !actual.permitsContinuation)
            #expect(final.download == .cancelled && final.registration == actual)
            #expect(await queue.report(for: first)?.registration == actual)
            #expect(reports[first]?.registration == actual)
            let traffic = await fixture.traffic.snapshot()
            let local = try await queue.reconcileManaged(first)
            #expect(local == actual)
            #expect(await queue.report(for: first)?.registration == local)
            #expect(await fixture.traffic.snapshot().total == traffic.total)
            #expect(await fixture.traffic.snapshot().postBeginTotal == 0)
            #expect(await source.attempts().count == 1)
            #expect(await queue.snapshot().items.first(where: { $0.id == next })?.state == .waiting)
            try await unchangedCancelledMaterial(fixture, receipt: receipt, evidence: evidence)
            gate.open(); await queue.shutdown(); await fixture.cleanup()
        } catch { gate.open(); await queue.shutdown(); await fixture.cleanup(); throw error }
    }
}
#endif
