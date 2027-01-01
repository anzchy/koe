#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeDownload
import KoeSession
@testable import KoeStore

// Each stage really fails inside the production path. Most withdraw a directory
// permission at that exact boundary, so the refusing call is a real syscall or a
// real SQLite error. partWrite/partSync use the existing DownloadDiskFault
// injection and must be reported as injected.
private enum StageCase: String, CaseIterable, Sendable {
    case partCreate, partWrite, partSync, publicationReceipt, publication, directorySync, registration, temporaryCleanup
}
private struct StageExpectation {
    let saved: Bool
    let fact: DownloadAttemptCopyFact
    let injected: Bool
    let duringFault: RepairFiles
    let operationsAfterRecheck: Int
    let action: LocalRepairAction?
    let afterCleanup: RepairFiles
}
// Fixed from the accepted spec before implementation. "1 formal" is the older copy.
private func expected(_ stage: StageCase) -> StageExpectation {
    let onlyOld = RepairFiles(partials: 0, formals: 1, inodes: 1), kept = RepairFiles(partials: 1, formals: 1, inodes: 2)
    let twoNames = RepairFiles(partials: 1, formals: 2, inodes: 2), clean = RepairFiles(partials: 0, formals: 2, inodes: 2)
    switch stage {
    case .partCreate: return .init(saved: false, fact: .noneFromThisAttempt, injected: false, duringFault: onlyOld, operationsAfterRecheck: 1, action: nil, afterCleanup: onlyOld)
    case .partWrite, .partSync: return .init(saved: false, fact: .noneFromThisAttempt, injected: true, duringFault: onlyOld, operationsAfterRecheck: 1, action: nil, afterCleanup: onlyOld)
    case .publicationReceipt: return .init(saved: false, fact: .completeUnpublished, injected: false, duringFault: kept, operationsAfterRecheck: 1, action: nil, afterCleanup: kept)
    case .publication: return .init(saved: false, fact: .completeUnpublished, injected: false, duringFault: kept, operationsAfterRecheck: 1, action: .reviewLocally, afterCleanup: kept)
    case .directorySync, .registration: return .init(saved: true, fact: .savedRegistrationUnconfirmed, injected: false, duringFault: twoNames, operationsAfterRecheck: 2, action: .cleanRedundantTemporary, afterCleanup: clean)
    case .temporaryCleanup: return .init(saved: true, fact: .savedRegistered, injected: false, duringFault: twoNames, operationsAfterRecheck: 2, action: .cleanRedundantTemporary, afterCleanup: clean)
    }
}

@Suite(.storeExecutor) struct StorageFaultStageTests {
    @Test(arguments: StageCase.allCases)
    private func eachStageFailureKeepsTheOldCopyStopsTheQueueAndRecoversOnlyLocally(stage: StageCase) async throws {
        let want = expected(stage)
        let fixture = try await PR46Fixture.make(count: 3), audio = fixture.audio
        let state = fixture.reference.location.appendingPathComponent("state")
        defer { _ = chmod(audio.path, 0o700); _ = chmod(state.path, 0o700) }
        let old = try await repairDownload(fixture, 2)
        guard case .saved(let oldCopy) = old.report.download, let oldAck = old.report.registration, oldAck.permitsContinuation,
              let oldID = oldAck.recordingID else { throw RepairSetupFailure() }
        try await repairSetTitle(fixture.library, RecordingID(oldID), "synthetic-kept-title")

        let observer: ManagedPublicationObserver = { phase, _ in
            switch (stage, phase) {
            case (.publicationReceipt, .receiptBefore), (.registration, .directorySynced): repairMode(state, 0o500)
            case (.publication, .beforePublication), (.directorySync, .linkedBeforeUnlink), (.temporaryCleanup, .beforeTemporaryUnlink): repairMode(audio, 0o500)
            default: break
            }
        }
        let fault: DownloadDiskFault = stage == .partWrite ? .writeAfter(10) : (stage == .partSync ? .syncFailure : .none)
        let recorder = DownloadStorageFaultRecorder(), source = fixture.source(automatic: false)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: audio, fault: fault, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: fixture.policy(observer: observer), recorder: recorder))
        let id = try await queue.enqueue(fixture.request(0)), next = try await queue.enqueue(fixture.request(1))
        let events = await queue.events(for: id)
        try await queue.start()
        let attempt = try #require(await source.attempts().first)
        if stage == .partCreate { repairMode(audio, 0o500) }
        await source.send(try pr46Wire(fixture.bytes), attempt: attempt); await source.windowEnd(attempt)
        let report = try await pr46Report(events)

        if case .saved(let copy) = report.download {
            #expect(want.saved); #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        } else { #expect(!want.saved); #expect(report.download == .failed(.storageFailure)) }
        #expect(report.attemptCopyFact == want.fact)
        let first = recorder.firstFault(for: attempt)
        #expect(first?.stage.rawValue == stage.rawValue)
        #expect(first?.injected == want.injected)
        #expect(try repairFiles(audio) == want.duringFault)
        // The queue stopped: the waiting item was never requested and an ordinary
        // start is refused until the failed item is settled explicitly.
        #expect(await source.attempts().count == 1)
        #expect(await queue.report(for: next) == nil)
        await #expect(throws: DownloadIssue.busy) { try await queue.start() }
        await queue.shutdown(); await fixture.library.close()

        repairMode(audio, 0o700); repairMode(state, 0o700)
        let traffic = await fixture.traffic.snapshot()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.reference)), repair = LocalRepair(library: reopened)
        let rechecked = try await repair.recheck()
        #expect(!rechecked.registrationStillRefused)
        #expect(rechecked.items.count == (want.action == nil ? 0 : 1))
        #expect(rechecked.items.first?.action == want.action)
        #expect(rechecked.unattributedTemporaries == (stage == .publicationReceipt ? 1 : 0) && rechecked.unattributedFiles == 0)
        #expect(try await repairRows(reopened) == [want.operationsAfterRecheck, want.operationsAfterRecheck, want.operationsAfterRecheck])
        #expect(try repairFiles(audio) == want.duringFault) // a recheck never removes or publishes a file
        for item in rechecked.items { _ = try await repair.cleanRedundantTemporary(item.operationID) }
        #expect(try repairFiles(audio) == want.afterCleanup)
        #expect(try await repair.recheck().items.count == (want.action == .reviewLocally ? 1 : 0))
        #expect(try await repairRows(reopened)[2] == want.operationsAfterRecheck)
        #expect(await fixture.traffic.snapshot() == traffic) // zero card, session or list traffic
        #expect(try Data(contentsOf: oldCopy.location) == fixture.bytes)
        let kept = try await reopened.recording(RecordingID(oldID))
        #expect(kept?.registration.title == "synthetic-kept-title" && kept?.registration.copy.id.rawValue == oldAck.copyID)
        await reopened.close(); await fixture.cleanup()
    }

    @Test func unwritableLibraryIsReportedBeforeAnyTransferIsRequested() async throws {
        let fixture = try await PR46Fixture.make(count: 2), state = fixture.reference.location.appendingPathComponent("state")
        defer { _ = chmod(state.path, 0o700) }
        let recorder = DownloadStorageFaultRecorder(), source = fixture.source()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: fixture.policy(), recorder: recorder))
        let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
        repairMode(state, 0o500)
        try await queue.start(); let report = try await pr46Report(events)
        #expect(report.download == .failed(.storageFailure) && report.attemptCopyFact == .noneFromThisAttempt)
        #expect(recorder.records().map(\.stage) == [.libraryPreflight])
        #expect(await source.attempts().isEmpty)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 0, inodes: 0))
        await queue.shutdown(); repairMode(state, 0o700); await fixture.cleanup()
    }

    // Injected at the policy boundary: a real shortage needs the controlled volume.
    @Test(arguments: [false, true]) func capacityRefusalBeforeTheRequestIsItsOwnStage(afterBegin: Bool) async throws {
        let fixture = try await PR46Fixture.make(count: 2), recorder = DownloadStorageFaultRecorder(), source = fixture.source()
        let refusing = StageCapacityRefusal(base: fixture.policy(), afterBegin: afterBegin)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: refusing, recorder: recorder))
        let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
        try await queue.start(); let report = try await pr46Report(events)
        #expect(report.download == .failed(.storageFailure) && report.attemptCopyFact == .noneFromThisAttempt)
        #expect(recorder.records().map(\.stage) == [.capacityPreflight])
        // This volume is not full, so the refusal must not be reported as "full".
        #expect(recorder.records().first?.cause == .unclassified)
        #expect(await source.attempts().isEmpty)
        await queue.shutdown(); await fixture.cleanup()
    }

    @Test func healthyTransferRecordsNoFaultAndLeavesNothingToRepair() async throws {
        let fixture = try await PR46Fixture.make(count: 2), recorder = DownloadStorageFaultRecorder()
        let queue = DownloadQueue(source: fixture.source(), directory: try DownloadDirectory(root: fixture.audio, faultRecorder: recorder),
                                  managedPolicy: DownloadStorageFaultPolicy(base: fixture.policy(), recorder: recorder))
        let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
        try await queue.start(); let report = try await pr46Report(events)
        #expect(report.registration?.permitsContinuation == true && report.attemptCopyFact == .savedRegistered)
        #expect(recorder.records().isEmpty)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        let inspected = try await LocalRepair(library: fixture.library).inspect()
        #expect(inspected.items.isEmpty && inspected.unattributedTemporaries == 0 && inspected.unattributedFiles == 0)
        await queue.shutdown(); await fixture.cleanup()
    }
}
private struct StageCapacityRefusal: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    let afterBegin: Bool
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        guard afterBegin else { throw DownloadIssue.storageFailure }; return try await base.begin(c)
    }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { throw DownloadIssue.storageFailure }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: permit, material: material) }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: permit, plan: plan) }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c, permit: permit, plan: plan, copy: copy) }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: permit, plan: plan) }
}
#endif
