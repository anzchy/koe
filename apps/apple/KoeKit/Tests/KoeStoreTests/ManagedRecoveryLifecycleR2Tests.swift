#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeProtocol
@testable import KoeStore

enum ManagedR2RecoveryAction: String, CaseIterable, Sendable { case retry, skip }
enum ManagedR2ReviewOrder: String, CaseIterable, Sendable {
    case cancelThenReview, reviewThenCancel, cancelWhilePreparingThenReview
}

// Only fault/ordering adapters. Every intent, receipt, disposition, registration,
// reception and filesystem mutation runs through the actual production objects.
private struct ManagedR2Policy: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    var failedName: String? = nil
    var preparationGate: PR46Gate? = nil
    var releaseGate: PR46Gate? = nil

    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        try await base.validateRequest(c, permit: permit)
    }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit,
                 material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        let plan = try await base.prepare(c, permit: permit, material: material)
        if c.request.entry.originalName == failedName {
            if let preparationGate { await preparationGate.hold() }
            throw StoreIssue.storageUnavailable // real durable receipt, lost prepare acknowledgement
        }
        return plan
    }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit,
                             plan: ManagedPublicationPlan) async throws {
        try await base.validatePublication(c, permit: permit, plan: plan)
    }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit,
                plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        try await base.commit(c, permit: permit, plan: plan, copy: copy)
    }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit,
                plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        try await base.lookup(c, permit: permit, plan: plan)
    }
    func releaseResources(_ c: ManagedDownloadContext) async {
        await base.releaseResources(c)
        if let releaseGate { await releaseGate.hold() }
    }
}

private func managedR2Signal(_ stream: AsyncStream<Void>) async throws {
    try await pr46Bounded {
        for await _ in stream { return }
        throw PR46SetupFailure.incompleteControl
    }
}
private func managedR2Names(_ directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
}
private struct ManagedR2ReceiptEvidence: Equatable, Sendable {
    let json: Data
    let checksum: String
}
private func managedR2Receipt(_ fixture: PR46Fixture, operation: OperationID) async throws -> ManagedR2ReceiptEvidence {
    let key: String = operation.rawValue.uuidString.lowercased()
    return try await fixture.library.withValidatedDatabase { database in
        try database.validatedRead { connection in
            let sql: String = "SELECT receipt_json,receipt_checksum FROM download_registration_handoffs WHERE operation_id=?"
            guard let row = try Row.fetchOne(connection, sql: sql, arguments: [key]) else {
                throw PR46SetupFailure.incompleteControl
            }
            let json: Data? = row["receipt_json"]
            let checksum: String? = row["receipt_checksum"]
            guard let json, let checksum else { throw PR46SetupFailure.incompleteControl }
            return ManagedR2ReceiptEvidence(json: json, checksum: checksum)
        }
    }
}

@Suite(.storeExecutor) struct ManagedRecoveryLifecycleR2Tests {
    @Test(arguments: ManagedR2RecoveryAction.allCases)
    func F3ACompleteLengthInvalidStrictOggIsOrdinaryFailureWithExplicitRecovery(action: ManagedR2RecoveryAction) async throws {
        let fixture = try await PR46Fixture.make()
        let policy = fixture.policy(), source = fixture.source(automatic: false)
        let settled = AsyncStream<Void>.makeStream()
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio),
                                  publicationProbe: probe, managedPolicy: policy)
        do {
            var invalid = fixture.bytes
            invalid[invalid.startIndex] = 0x58 // same length, invalid Ogg capture; NOT a bad protocol CRC
            #expect(invalid.count == fixture.bytes.count)
            #expect(throws: DownloadIssue.invalidOgg) { try DownloadOgg.validate(invalid) }
            try DownloadOgg.validate(fixture.bytes)
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let firstEvents = await queue.events(for: first)
            let received = await queue.events(for: first)
            let nextEvents = await queue.events(for: next)
            try await queue.start()
            let attempt = try #require(await source.attempts().first)
            await source.send(try pr46Wire(invalid), attempt: attempt) // actual Frame encoder recomputes valid frame CRCs
            try await pr46WaitBytes(received, target: UInt64(invalid.count))
            #expect(await queue.snapshot().items.first(where: { $0.id == first })?.received == UInt64(invalid.count))
            await source.windowEnd(attempt)
            let failure = try await pr46Report(firstEvents)
            try await managedR2Signal(settled.stream) // actual close has finished; not a resource-release race
            #expect(failure.download == .failed(.invalidContent))
            #expect(await queue.failureHistory(for: first).contains(.invalidOgg))
            #expect(try managedR2Names(fixture.audio).isEmpty) // incomplete invalid object really removed
            #expect(await policy.observation(for: attempt)?.receipt == nil)
            #expect(await queue.managedRegistration(for: first) == nil) // no complete receipted material to review
            #expect(await source.attempts().count == 1)
            #expect(await fixture.traffic.snapshot().postBeginTotal == 0)
            var actionIssue: DownloadIssue?
            do {
                switch action {
                case .retry: try await queue.retry(first)
                case .skip: try await queue.skip(first)
                }
            } catch { actionIssue = error as? DownloadIssue ?? .stateUnknown }
            #expect(actionIssue == nil)
            #expect(await source.attempts().count == 2) // only the explicit command may issue another request
            if actionIssue == nil {
                let retried = try #require(await source.attempts().last)
                #expect(retried != attempt)
                let resultEvents: AsyncThrowingStream<DownloadEvent, any Error>
                if action == .retry { resultEvents = await queue.events(for: first) }
                else { resultEvents = nextEvents }
                await source.send(try pr46Wire(fixture.bytes), attempt: retried)
                await source.windowEnd(retried)
                let recovered = try await pr46Report(resultEvents)
                #expect(recovered.registration?.permitsContinuation == true)
                if case .saved(let copy) = recovered.download { #expect(try Data(contentsOf: copy.location) == fixture.bytes) }
                else { Issue.record("F3A explicit recovery did not preserve a healthy complete copy") }
            }
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func HealthyStrictCompleteFileRemainsAnIndependentPositiveControl() async throws {
        let fixture = try await PR46Fixture.make(count: 1), policy = fixture.policy(), source = fixture.source()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy)
        do {
            try DownloadOgg.validate(fixture.bytes)
            let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
            try await queue.start()
            let result = try await pr46Report(events)
            await queue.shutdown() // joins all cleanup before this positive inspects stable facts
            #expect(result.registration?.permitsContinuation == true)
            #expect(await source.attempts().count == 1)
            if case .saved(let copy) = result.download { #expect(try Data(contentsOf: copy.location) == fixture.bytes) }
            else { Issue.record("Healthy strict-content positive did not save") }
            #expect(try managedR2Names(fixture.audio).filter { $0.hasPrefix(".partial-") }.isEmpty)
            await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test(arguments: ManagedR2ReviewOrder.allCases)
    func F3BCancelledReceiptOwnerCanFinishLocalReviewThenExplicitlyStartOtherWaitingItem(order: ManagedR2ReviewOrder) async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let gate = PR46Gate(), settled = AsyncStream<Void>.makeStream(), cancelled = AsyncStream<Void>.makeStream()
        let policy = ManagedR2Policy(base: base, failedName: fixture.request().entry.originalName,
                                     preparationGate: order == .cancelWhilePreparingThenReview ? gate : nil)
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in
            if phase == .cancellationObserved { cancelled.continuation.yield(()) }
        }, asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio),
                                  publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), next = try await queue.enqueue(fixture.request(1))
            let firstEvents = await queue.events(for: first), nextEvents = await queue.events(for: next)
            try await queue.start()
            if order == .cancelWhilePreparingThenReview {
                try await pr46Bounded { await gate.ready() } // real receipt is already durable; prepare hasn't thrown yet
                let cancelReturned = AsyncStream<Void>.makeStream()
                let cancelTask = Task {
                    await queue.cancelItem(first)
                    cancelReturned.continuation.yield(())
                }
                try await managedR2Signal(cancelled.stream) // cancellation actually entered the owner join
                #expect(await source.attempts().count == 1)
                gate.open()
                try await managedR2Signal(cancelReturned.stream)
                await cancelTask.value // already signalled return; never an unbounded timed Task.value probe
            }
            _ = try await pr46Report(firstEvents)
            try await managedR2Signal(settled.stream)
            let attempt = try #require(await source.attempts().first)
            let receipt = try #require(await base.observation(for: attempt)?.receipt)
            let part = fixture.reference.location.appendingPathComponent(receipt.part.value)
            let destination = fixture.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
            let originalReceipt = try await managedR2Receipt(fixture, operation: receipt.intent.operationID)
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            let handoff = DownloadRegistrationHandoff(library: fixture.library)
            #expect(try await handoff.resolution(for: receipt.intent.operationID)?.state == .receiptDurable)
            var reviewIssue: DownloadIssue?
            var local: ManagedRegistrationAcknowledgement?
            if order == .reviewThenCancel {
                let traffic = await fixture.traffic.snapshot()
                do { local = try await queue.reconcileManaged(first) }
                catch { reviewIssue = error as? DownloadIssue ?? .stateUnknown }
                #expect(await fixture.traffic.snapshot().total == traffic.total)
                await queue.cancelItem(first) // item-scoped; the other waiting authorization remains intact
            } else {
                if order == .cancelThenReview { await queue.cancelItem(first) }
                let traffic = await fixture.traffic.snapshot()
                do { local = try await queue.reconcileManaged(first) }
                catch { reviewIssue = error as? DownloadIssue ?? .stateUnknown }
                #expect(await fixture.traffic.snapshot().total == traffic.total)
            }
            #expect(reviewIssue == nil)
            #expect(local?.state == .pendingReview && local?.permitsContinuation == false)
            #expect(await queue.snapshot().items.first(where: { $0.id == first })?.state == .cancelled)
            #expect(await queue.snapshot().items.first(where: { $0.id == next })?.state == .waiting)
            #expect(await source.attempts().count == 1) // neither cancel nor local review starts anything
            #expect(await fixture.traffic.snapshot().postBeginTotal == 0) // no hidden session/list/verification traffic either
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(try await managedR2Receipt(fixture, operation: receipt.intent.operationID) == originalReceipt)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            var startIssue: DownloadIssue?
            do { try await queue.start() } catch { startIssue = error as? DownloadIssue ?? .stateUnknown }
            #expect(startIssue == nil)
            #expect(await source.attempts().count == 2)
            if startIssue == nil {
                let nextReport = try await pr46Report(nextEvents)
                #expect(nextReport.registration?.permitsContinuation == true)
                if case .saved(let copy) = nextReport.download { #expect(try Data(contentsOf: copy.location) == fixture.bytes) }
                else { Issue.record("F3B explicit start did not save the other authorized item") }
            }
            #expect(try Data(contentsOf: part) == fixture.bytes)
            #expect(try await managedR2Receipt(fixture, operation: receipt.intent.operationID) == originalReceipt)
            #expect(try await handoff.resolution(for: receipt.intent.operationID)?.registered == nil)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            gate.open(); await queue.shutdown(); await fixture.cleanup()
        } catch { gate.open(); await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func R2F1CompletionRemainsInvisibleUntilRealResourceReleaseReturns() async throws {
        let fixture = try await PR46Fixture.make(), base = fixture.policy(), source = fixture.source()
        let gate = PR46Gate()
        let policy = ManagedR2Policy(base: base, releaseGate: gate)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy)
        do {
            let first = try await queue.enqueue(fixture.request()), firstEvents = await queue.events(for: first)
            try await queue.start()
            try await pr46Bounded { await gate.ready() } // actual base.releaseResources has completed; wrapper still owns close barrier
            #expect(await queue.managedRegistration(for: first)?.permitsContinuation == true) // the real Store commit succeeded
            #expect(await queue.report(for: first) == nil) // deterministic RED: current source exposes its finished report here
            #expect(await source.attempts().count == 1)
            gate.open() // always release even when the preceding expectation failed
            let result = try await pr46Report(firstEvents)
            #expect(result.registration?.permitsContinuation == true)
            if case .saved(let copy) = result.download { #expect(try Data(contentsOf: copy.location) == fixture.bytes) }
            else { Issue.record("R2F1 release barrier lost a saved file") }
            var reviewIssue: DownloadIssue?
            do {
                let reviewed = try await queue.reconcileManaged(first)
                #expect(reviewed.permitsContinuation)
            } catch { reviewIssue = error as? DownloadIssue ?? .stateUnknown }
            #expect(reviewIssue == nil) // immediate control from completion, no sleep or settling poll
            let next = try await queue.enqueue(fixture.request(1)), nextEvents = await queue.events(for: next)
            var startIssue: DownloadIssue?
            do { try await queue.start() } catch { startIssue = error as? DownloadIssue ?? .stateUnknown }
            #expect(startIssue == nil)
            if startIssue == nil {
                let nextReport = try await pr46Report(nextEvents)
                #expect(nextReport.registration?.permitsContinuation == true)
                #expect(await source.attempts().count == 2)
            }
            gate.open(); await queue.shutdown(); await fixture.cleanup()
        } catch { gate.open(); await queue.shutdown(); await fixture.cleanup(); throw error }
    }
}
#endif
