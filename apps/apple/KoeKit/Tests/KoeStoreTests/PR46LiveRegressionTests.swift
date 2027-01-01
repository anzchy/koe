#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeProtocol
import KoeSession
@testable import KoeStore

private final class PR46OperationLog: @unchecked Sendable {
    private let lock=NSLock()
    private var values:[UUID]=[]
    func append(_ boundary:ManagedPublicationBoundary,_ operation:UUID) {
        if boundary == .transactionBeforeCommit || boundary == .transactionCommitted { lock.lock();values.append(operation);lock.unlock() }
    }
    func operations() -> Set<UUID> { lock.lock();defer { lock.unlock() };return Set(values) }
}
private struct PR46AfterReceiptFailure: ManagedDownloadPolicy {
    let base:DownloadRegistrationPolicy
    func begin(_ c:ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit) async throws { try await base.validateRequest(c,permit:permit) }
    func prepare(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,material:DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        let plan=try await base.prepare(c,permit:permit,material:material)
        if c.request.entry.originalName.hasSuffix("-1") { throw StoreIssue.storageUnavailable }
        return plan
    }
    func validatePublication(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws { try await base.validatePublication(c,permit:permit,plan:plan) }
    func commit(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan,copy:LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c,permit:permit,plan:plan,copy:copy) }
    func lookup(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c,permit:permit,plan:plan) }
}
// Existing public identity-validation closure injects a one-shot FINAL sync-step
// failure only after actual unlink. This does not claim a kernel fsync return
// error; a true fsync-RC seam is separately requested, production untouched.
private final class PR46AfterUnlinkFault: @unchecked Sendable {
    private let lock=NSLock()
    private var part:URL?,target:URL?,fired=false
    func bind(_ material:DownloadPreparedPublication) { lock.lock();part=material.partialLocation;target=material.destination;lock.unlock() }
    func validate() throws {
        lock.lock();defer { lock.unlock() }
        if !fired,let part,let target,!FileManager.default.fileExists(atPath:part.path),FileManager.default.fileExists(atPath:target.path) {
            fired=true;throw DownloadIssue.storageFailure
        }
    }
    func didFire() -> Bool { lock.lock();defer { lock.unlock() };return fired }
    func missingPart() -> Bool { lock.lock();defer { lock.unlock() };return part.map { !FileManager.default.fileExists(atPath:$0.path) } ?? false }
}
private struct PR46FinalizeFaultPolicy: ManagedDownloadPolicy {
    let base:DownloadRegistrationPolicy
    let fault:PR46AfterUnlinkFault
    func begin(_ c:ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        let original=try await base.begin(c)
        let directory=try ManagedPublicationDirectory(existing:original.directory.root) { try original.directory.validateNow();try fault.validate() }
        return ManagedDownloadPermit(id:original.id,operationID:original.operationID,context:c,directory:directory)
    }
    func validateRequest(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit) async throws { try await base.validateRequest(c,permit:permit) }
    func prepare(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,material:DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        let plan=try await base.prepare(c,permit:permit,material:material);fault.bind(material);return plan
    }
    func validatePublication(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws { try await base.validatePublication(c,permit:permit,plan:plan) }
    func commit(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan,copy:LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c,permit:permit,plan:plan,copy:copy) }
    func lookup(_ c:ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c,permit:permit,plan:plan) }
}
@Suite(.storeExecutor) struct PR46LiveRegressionTests {
    @Test func F2NoSessionOrListTrafficAfterBeginAndDisconnectAfterCompleteBytesDoesNotBlockLocalPublication() async throws {
        let fixture=try await PR46Fixture.make(),policy=fixture.policy(),source=fixture.source(automatic:false)
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:policy)
        do {
            let id=try await queue.enqueue(fixture.request()),progress=await queue.events(for:id),finished=await queue.events(for:id)
            try await queue.start();let attempt=try #require(await source.attempts().first)
            await source.send(try pr46Wire(fixture.bytes),attempt:attempt)
            try await pr46WaitBytes(progress,target:73) // actual full receive BEFORE invalidating card providers
            await fixture.traffic.disconnect();await source.windowEnd(attempt)
            let report=try await pr46Report(finished),traffic=await fixture.traffic.snapshot()
            try pr46RecordTraffic("F2-complete-provider-unavailable",traffic)
            #expect(traffic.postBeginTotal == 0)
            #expect(report.registration?.permitsContinuation == true)
            if case .saved(let copy)=report.download { #expect(try Data(contentsOf:copy.location) == fixture.bytes) }
            else { Issue.record("F2 complete received bytes did not become a registered local copy") }
            await queue.shutdown();await fixture.cleanup()
        } catch { await queue.shutdown();await fixture.cleanup();throw error }
    }
    @Test func F2CancellationAfterDurableReceiptMakesZeroFurtherCardProviderCalls() async throws {
        let fixture=try await PR46Fixture.make(),policy=fixture.policy(),source=fixture.source(),gate=PR46Gate()
        let acknowledged=AsyncStream<Void>.makeStream()
        let probe=DownloadPublicationProbe(synchronous:{ phase,_ in if phase == .cancellationObserved { acknowledged.continuation.yield(()) } },
            asynchronous:{ phase,_ in if phase == .prepared { await gate.hold() } })
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),publicationProbe:probe,managedPolicy:policy)
        do {
            let id=try await queue.enqueue(fixture.request());_ = try await queue.enqueue(fixture.request(1));let finished=await queue.events(for:id)
            try await queue.start();try await pr46Bounded { await gate.ready() }
            let attempt=try #require(await source.attempts().first),receipt=try #require(await policy.observation(for:attempt)?.receipt)
            #expect(try await DownloadRegistrationHandoff(library:fixture.library).resolution(for:receipt.intent.operationID)?.state == .receiptDurable)
            let cancellation=Task { await queue.cancelRemaining() }
            try await pr46Bounded { for await _ in acknowledged.stream { break } }
            _ = await queue.snapshot();await fixture.traffic.cancelObserved()
            gate.open();await cancellation.value
            let report=try await pr46Report(finished),traffic=await fixture.traffic.snapshot()
            try pr46RecordTraffic("F2-cancel-after-receipt",traffic)
            #expect(traffic.postBeginTotal == 0 && traffic.postCancelTotal == 0)
            #expect(report.registration?.permitsContinuation == true)
            #expect(await source.attempts().count == 1)
            await queue.shutdown();await fixture.cleanup()
        } catch { gate.open();await queue.shutdown();await fixture.cleanup();throw error }
    }
    @Test func F2PreRequestVerificationAndHealthyCompleteFlowAreIndependentPositiveControls() async throws {
        let fixture=try await PR46Fixture.make(),policy=fixture.policy(),source=fixture.source()
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:policy)
        let id=try await queue.enqueue(fixture.request()),finished=await queue.events(for:id)
        try await queue.start();let report=try await pr46Report(finished),traffic=await fixture.traffic.snapshot()
        #expect((traffic.total["session.verify"] ?? 0)>0 && (traffic.total["list.count"] ?? 0)>0 && (traffic.total["list.window"] ?? 0)>0)
        #expect(report.registration?.permitsContinuation == true)
        await queue.shutdown();await fixture.cleanup()
    }
    @Test func F3PreRecordFailureCanBeLocallyReviewedAndExplicitlySkippedWithoutAutoPublicationOrResend() async throws {
        let fixture=try await PR46Fixture.make(),base=fixture.policy(),source=fixture.source()
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:PR46AfterReceiptFailure(base:base))
        let id=try await queue.enqueue(fixture.request()),next=try await queue.enqueue(fixture.request(1))
        let first=await queue.events(for:id),second=await queue.events(for:next)
        try await queue.start();_ = try await pr46Report(first)
        let attempt=try #require(await source.attempts().first),receipt=try #require(await base.observation(for:attempt)?.receipt)
        #expect(try Data(contentsOf:fixture.reference.location.appendingPathComponent(receipt.part.value)) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath:fixture.reference.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        var reviewed:ManagedRegistrationAcknowledgement?,reviewIssue:DownloadIssue?
        do { reviewed=try await queue.reconcileManaged(id) } catch { reviewIssue=error as? DownloadIssue ?? .stateUnknown }
        #expect(reviewIssue == nil)
        #expect(reviewed?.state == .pendingReview && reviewed?.permitsContinuation == false)
        #expect(await source.attempts().count == 1) // local review itself NEVER sends/publishes
        var skipIssue:DownloadIssue?
        do { try await queue.skip(id) } catch { skipIssue=error as? DownloadIssue ?? .stateUnknown }
        #expect(skipIssue == nil) // explicit action after confirmed local retain/review
        #expect(await source.attempts().count == 2)
        if skipIssue == nil { #expect(try await pr46Report(second).registration?.permitsContinuation == true) }
        #expect(try Data(contentsOf:fixture.reference.location.appendingPathComponent(receipt.part.value)) == fixture.bytes)
        await queue.shutdown();await fixture.cleanup()
    }
    @Test func F3UnlinkSuccessThenOneShotFinalSynchronizationFailureIsLocallyReentrant() async throws {
        let fixture=try await PR46Fixture.make(),base=fixture.policy(),source=fixture.source(),fault=PR46AfterUnlinkFault()
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:PR46FinalizeFaultPolicy(base:base,fault:fault))
        let id=try await queue.enqueue(fixture.request()),finished=await queue.events(for:id)
        try await queue.start();let report=try await pr46Report(finished)
        #expect(fault.didFire() && fault.missingPart()) // actual unlink completed, then synchronize's validation threw ONCE
        #expect(report.registration?.state == .registered && report.registration?.requiresReview == true)
        let retry=try await queue.reconcileManaged(id)
        #expect(retry.permitsContinuation && retry.requiresReview == false)
        #expect(await source.attempts().count == 1)
        if case .saved(let copy)=report.download { #expect(try Data(contentsOf:copy.location) == fixture.bytes) }
        else { Issue.record("F3 actual committed physical copy disappeared") }
        await queue.shutdown();await fixture.cleanup()
    }
    @Test func F3AlreadyCompletedFinalizationRemainsLocallyIdempotentWithoutAnotherRequest() async throws {
        let fixture=try await PR46Fixture.make(),base=fixture.policy(),source=fixture.source()
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:base)
        let id=try await queue.enqueue(fixture.request()),finished=await queue.events(for:id)
        try await queue.start();let report=try await pr46Report(finished)
        #expect(report.registration?.permitsContinuation == true)
        let first=try await queue.reconcileManaged(id),second=try await queue.reconcileManaged(id)
        #expect(first.permitsContinuation && second == first)
        #expect(await source.attempts().count == 1)
        await queue.shutdown();await fixture.cleanup()
    }
    @Test func F5_M1NormalLiveRegistrationIsNotRecovery() async throws {
        let fixture=try await PR46Fixture.make(),base=fixture.policy(),source=fixture.source()
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:base)
        let id=try await queue.enqueue(fixture.request()),finished=await queue.events(for:id)
        try await queue.start();let report=try await pr46Report(finished),attempt=try #require(await source.attempts().first)
        let intent=try #require(await base.observation(for:attempt)?.intent)
        #expect(report.registration?.permitsContinuation == true)
        #expect(try await DownloadRegistrationHandoff(library:fixture.library).resolution(for:intent.operationID)?.recovered == false)
        await queue.shutdown();await fixture.cleanup()
    }
    @Test func F5_M1LiveCommitDoesNotModifyAnotherIntentOrEmitItsTransactionCallbacks() async throws {
        let fixture=try await PR46Fixture.make(),baseA=fixture.policy(),sourceA=fixture.source()
        let a=DownloadQueue(source:sourceA,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:PR46NoCommit(base:baseA))
        let aid=try await a.enqueue(fixture.request()),aevents=await a.events(for:aid)
        try await a.start();_ = try await pr46Report(aevents)
        let attemptA=try #require(await sourceA.attempts().first),intentA=try #require(await baseA.observation(for:attemptA)?.intent)
        let handoff=DownloadRegistrationHandoff(library:fixture.library),before=try #require(try await handoff.resolution(for:intentA.operationID))
        #expect(before.state == .receiptDurable && before.registered == nil)
        // A second synthetic card is genuinely receiving (no bytes yet), so
        // its durable intent is ACTIVE rather than merely a hand-planted row.
        let activeTraffic=PR46Traffic(),activeContext=SessionContext(generation:UUID(),identity:.verifiedSerial("SYNTHETIC-PR46-OTHER"),firmware:fixture.choices[0].session.firmware)
        let activeSessions=PR46Sessions(activeContext,traffic:activeTraffic)
        let activeEntry=RecordingEntry(index:"1",originalName:"synthetic-active-other",recordedTime:"20260101000000",byteCount:73)
        let activeListing=RecordingListing(sessions:activeSessions,adapter:PR46ListWire(entries:[activeEntry],traffic:activeTraffic))
        _ = try await activeListing.refresh();let activeChoice=try await activeListing.prepareSelection(activeEntry)
        let activePolicy=DownloadRegistrationPolicy(library:fixture.library,selection:activeChoice,sessions:activeSessions,lists:activeListing)
        let activeSource=PR46Source(bytes:fixture.bytes,traffic:activeTraffic,automatic:false)
        let activeQueue=DownloadQueue(source:activeSource,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:activePolicy)
        _ = try await activeQueue.enqueue(.init(session:activeChoice.session,entry:activeChoice.entry,candidate:activeChoice.candidate,forceDownload:activeChoice.forceDownload))
        try await activeQueue.start();let activeAttempt=try #require(await activeSource.attempts().first)
        let inactive=try #require(await activePolicy.observation(for:activeAttempt)?.intent),log=PR46OperationLog()
        #expect(try await handoff.resolution(for:inactive.operationID)?.state == .intended)
        let baseB=fixture.policy(observer:{ boundary,operation in log.append(boundary,operation) }),sourceB=fixture.source()
        let b=DownloadQueue(source:sourceB,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:baseB)
        let bid=try await b.enqueue(fixture.request(1)),bevents=await b.events(for:bid)
        try await b.start();let report=try await pr46Report(bevents)
        let attemptB=try #require(await sourceB.attempts().first),intentB=try #require(await baseB.observation(for:attemptB)?.intent)
        #expect(report.registration?.permitsContinuation == true)
        let after=try #require(try await handoff.resolution(for:intentA.operationID))
        #expect(after.state == before.state && after.registered == nil)
        #expect(try await handoff.resolution(for:inactive.operationID)?.state == .intended)
        #expect(log.operations() == Set([intentB.operationID.rawValue]))
        await b.shutdown();await activeQueue.shutdown();await a.shutdown();await fixture.cleanup()
    }
    @Test func F5_M1SettledHistoricalOperationIsNotRewrittenByAnotherLiveCommit() async throws {
        let fixture=try await PR46Fixture.make(),baseA=fixture.policy(),sourceA=fixture.source()
        let a=DownloadQueue(source:sourceA,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:baseA)
        let aid=try await a.enqueue(fixture.request()),events=await a.events(for:aid)
        try await a.start();_ = try await pr46Report(events);await a.shutdown()
        let token=try #require(await sourceA.attempts().first),intent=try #require(await baseA.observation(for:token)?.intent),key=intent.operationID.rawValue.uuidString.lowercased()
        try await fixture.library.withValidatedDatabase { db in try db.validatedWrite { connection in
            try connection.execute(sql:"CREATE TABLE pr46_update_audit(operation_id TEXT)")
            try connection.execute(sql:"CREATE TRIGGER pr46_history_update AFTER UPDATE ON download_registration_handoffs WHEN OLD.operation_id='"+key+"' BEGIN INSERT INTO pr46_update_audit VALUES(OLD.operation_id); END")
        } }
        let baseB=fixture.policy(),sourceB=fixture.source(),b=DownloadQueue(source:sourceB,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:baseB)
        let bid=try await b.enqueue(fixture.request(1)),finished=await b.events(for:bid)
        try await b.start();#expect(try await pr46Report(finished).registration?.permitsContinuation == true)
        let writes=try await fixture.library.withValidatedDatabase { db in try db.validatedRead { try Int.fetchOne($0,sql:"SELECT count(*) FROM pr46_update_audit") ?? -1 } }
        #expect(writes == 0)
        // Independent positive: this real SQLite trigger MUST count an explicit
        // actual update, so zero cannot be a broken measurement mechanism.
        let next=try await fixture.library.withValidatedDatabase { db in try db.validatedWrite { connection in
            try connection.execute(sql:"UPDATE download_registration_handoffs SET recovered=recovered WHERE operation_id=?",arguments:[key])
            return try Int.fetchOne(connection,sql:"SELECT count(*) FROM pr46_update_audit") ?? -1
        } }
        #expect(next == writes+1)
        await b.shutdown();await fixture.cleanup()
    }

    @Test func F5_M1CorruptHistoricalReceiptDoesNotBlockAnUnrelatedLiveOperation() async throws {
        let fixture=try await PR46Fixture.make(),baseA=fixture.policy(),sourceA=fixture.source()
        let a=DownloadQueue(source:sourceA,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:PR46NoCommit(base:baseA))
        let aid=try await a.enqueue(fixture.request()),aevents=await a.events(for:aid)
        try await a.start();_ = try await pr46Report(aevents)
        let attempt=try #require(await sourceA.attempts().first),intent=try #require(await baseA.observation(for:attempt)?.intent),key=intent.operationID.rawValue.uuidString.lowercased()
        try await fixture.library.withValidatedDatabase { db in try db.validatedWrite { try $0.execute(sql:"UPDATE download_registration_handoffs SET receipt_json=? WHERE operation_id=?",arguments:[Data("{}".utf8),key]) } }
        let baseB=fixture.policy(),sourceB=fixture.source()
        let b=DownloadQueue(source:sourceB,directory:try DownloadDirectory(root:fixture.audio),managedPolicy:baseB)
        let bid=try await b.enqueue(fixture.request(1)),bevents=await b.events(for:bid)
        try await b.start();let report=try await pr46Report(bevents)
        #expect(report.registration?.permitsContinuation == true)
        let unchanged=try await fixture.library.withValidatedDatabase { db in try db.validatedRead { try Data.fetchOne($0,sql:"SELECT receipt_json FROM download_registration_handoffs WHERE operation_id=?",arguments:[key]) == Data("{}".utf8) } }
        #expect(unchanged)
        await #expect(throws:StoreIssue.storageUnavailable) { _ = try await DownloadRegistrationHandoff(library:fixture.library).resolution(for:intent.operationID) }
        await b.shutdown();await a.shutdown();await fixture.cleanup()
    }
}
#endif
