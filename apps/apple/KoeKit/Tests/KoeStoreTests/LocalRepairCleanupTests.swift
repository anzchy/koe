#if os(macOS)
import Foundation
import Darwin
import Testing
import GRDB
import KoeDownload
@testable import KoeStore

private enum CleanupConflict: String, CaseIterable, Sendable {
    case reuseOriginalMissing, reuseOriginalDamaged, reuseOriginalLostAtUnlink, reuseTemporaryReplaced
    case publishFormalMissing, publishTemporaryReplaced, publishThirdName, receiptUnreadable
}
private func replaceWithTwin(_ url: URL, bytes: Data) throws {
    // Same bytes, different inode: content alone is not ownership.
    let twin = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("twin-" + UUID().uuidString)
    try bytes.write(to: twin, options: .withoutOverwriting)
    guard rename(twin.path, url.path) == 0 else { throw RepairSetupFailure() }
}

@Suite(.storeExecutor) struct LocalRepairCleanupTests {
    @Test func publishedDuplicateNameIsRemovedOnceAndFormalFileIsUntouched() async throws {
        let fixture = try await PR46Fixture.make(), residue = try await repairResidue(fixture)
        #expect(try repairFiles(fixture.audio) == .init(partials: 1, formals: 1, inodes: 1))
        let repair = LocalRepair(library: fixture.library), before = try await repair.inspect()
        #expect(before.items.count == 1)
        #expect(before.items.first?.operationID == residue.operation && before.items.first?.registration == .registered)
        #expect(before.items.first?.formalFile == .verified && before.items.first?.temporaryFile == .redundantName)
        #expect(before.items.first?.action == .cleanRedundantTemporary)
        let first = try await repair.cleanRedundantTemporary(residue.operation)
        #expect(first == .init(operationID: residue.operation, outcome: .removed, directorySynced: true, formalCopyVerifiedAfterwards: true))
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        #expect(try Data(contentsOf: residue.formal) == fixture.bytes)
        let again = try await repair.cleanRedundantTemporary(residue.operation)
        #expect(again.outcome == .alreadyClean)
        #expect(try await repairRows(fixture.library) == [1, 1, 1])
        await fixture.cleanup()
    }
    @Test func reusedOriginalStaysWhileTheRepeatedTemporaryIsRemoved() async throws {
        let fixture = try await PR46Fixture.make()
        let original = try await repairDownload(fixture)
        try await repairSetTitle(fixture.library, RecordingID(#require(original.report.registration?.recordingID)), "synthetic-kept-title")
        let residue = try await repairResidue(fixture)
        guard case .saved(let copy) = original.report.download else { throw RepairSetupFailure() }
        #expect(residue.formal == copy.location)
        #expect(try repairFiles(fixture.audio) == .init(partials: 1, formals: 1, inodes: 2))
        let repair = LocalRepair(library: fixture.library)
        #expect(try await repair.inspect().items.first?.temporaryFile == .redundantDuplicate)
        #expect(try await repair.cleanRedundantTemporary(residue.operation).outcome == .removed)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        #expect(try await repairRows(fixture.library) == [1, 1, 2]) // one recording, one copy, two settled operations
        let recording = RecordingID(try #require(original.report.registration?.recordingID))
        #expect(try await fixture.library.recording(recording)?.registration.title == "synthetic-kept-title")
        await fixture.cleanup()
    }
    // Two stacked residues: the reused original still carries its own second name.
    @Test func reuseOfAStillDoubleNamedOriginalCleansBothWithoutLosingTheOnlyCopy() async throws {
        let fixture = try await PR46Fixture.make()
        let first = try await repairResidue(fixture), second = try await repairResidue(fixture)
        #expect(first.formal == second.formal)
        #expect(try repairFiles(fixture.audio) == .init(partials: 2, formals: 1, inodes: 2))
        let repair = LocalRepair(library: fixture.library)
        for operation in [second.operation, first.operation] {
            #expect(try await repair.cleanRedundantTemporary(operation).outcome == .removed)
        }
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        #expect(try Data(contentsOf: first.formal) == fixture.bytes)
        await fixture.cleanup()
    }

    @Test(arguments: CleanupConflict.allCases)
    private func anyLostProofBeforeRemovalKeepsEveryRemainingFile(conflict: CleanupConflict) async throws {
        let fixture = try await PR46Fixture.make(), bytes = fixture.bytes
        let reuse = conflict.rawValue.hasPrefix("reuse")
        if reuse { _ = try await repairDownload(fixture) }
        let residue = try await repairResidue(fixture), formal = residue.formal
        let away = fixture.parent.appendingPathComponent("moved-away.ogg"), alias = fixture.audio.appendingPathComponent("third-name.ogg")
        var observer: (@Sendable (LocalRepairBoundary) -> Void)?
        let reason: LocalRepairRetentionReason
        switch conflict {
        case .reuseOriginalMissing, .publishFormalMissing:
            try FileManager.default.moveItem(at: formal, to: away); reason = .formalCopyUnverified
        case .reuseOriginalDamaged:
            try Data(repeating: 0, count: bytes.count).write(to: formal); reason = .formalCopyUnverified
        case .reuseOriginalLostAtUnlink:
            observer = { if $0 == .beforeTemporaryUnlink { #expect(rename(formal.path, away.path) == 0) } }; reason = .formalCopyUnverified
        case .reuseTemporaryReplaced, .publishTemporaryReplaced:
            try replaceWithTwin(residue.part, bytes: bytes); reason = .temporaryConflict
        case .publishThirdName:
            try FileManager.default.linkItem(at: formal, to: alias); reason = .formalCopyUnverified
        case .receiptUnreadable:
            let key = residue.operation.rawValue.uuidString.lowercased()
            try await fixture.library.withValidatedDatabase { db in try db.validatedWrite {
                try $0.execute(sql: "UPDATE download_registration_handoffs SET receipt_json=? WHERE operation_id=?", arguments: [Data("{}".utf8), key])
            } }
            reason = .evidenceUnreadable
        }
        let names = try repairFiles(fixture.audio)
        let repair = LocalRepair(library: fixture.library, observer: observer)
        if observer == nil {
            let item = try await repair.inspect().items.first
            #expect(item?.operationID == residue.operation && item?.action == .reviewLocally)
        }
        let result = try await repair.cleanRedundantTemporary(residue.operation)
        #expect(result.outcome == .retained(reason))
        #expect(try Data(contentsOf: residue.part) == bytes)
        if observer == nil { #expect(try repairFiles(fixture.audio) == names) }
        if repairExists(away) { #expect(try Data(contentsOf: away) == bytes) }
        await fixture.cleanup()
    }

    @Test func unregisteredReceiptAndUnknownObjectsAreNeverCleanupTargets() async throws {
        let fixture = try await PR46Fixture.make(), audio = fixture.audio
        let failed = try await repairDownload(fixture, fault: .publishFailure)
        let material = try #require(failed.material), operation = try #require(failed.operation)
        let strangerPart = audio.appendingPathComponent(".partial-stranger"), strangerFile = audio.appendingPathComponent("stranger.ogg")
        try fixture.bytes.write(to: strangerPart); try fixture.bytes.write(to: strangerFile)
        let repair = LocalRepair(library: fixture.library), report = try await repair.recheck()
        #expect(report.items.count == 1)
        #expect(report.items.first?.temporaryFile == .completeUnpublished && report.items.first?.formalFile == .notPublished)
        #expect(report.items.first?.action == .reviewLocally)
        #expect(report.unattributedTemporaries == 1 && report.unattributedFiles == 1)
        #expect(try await repair.cleanRedundantTemporary(operation).outcome == .retained(.notCommitted))
        await #expect(throws: StoreIssue.notFound) { _ = try await repair.cleanRedundantTemporary(OperationID()) }
        for url in [material.partialLocation, strangerPart, strangerFile] { #expect(try Data(contentsOf: url) == fixture.bytes) }
        #expect(!repairExists(material.destination)) // still no automatic publication
        #expect(try await repairRows(fixture.library) == [0, 0, 0])
        await fixture.cleanup()
    }

    // The live queue has committed but not yet finalized. A concurrent repair must
    // neither take its temporary name nor turn its success into a false review.
    @Test func liveDownloadKeepsOwnershipOfItsTemporaryName() async throws {
        let fixture = try await PR46Fixture.make(), gate = PR46Gate(), policy = LiveCommitGate(base: fixture.policy(), gate: gate)
        let queue = DownloadQueue(source: fixture.source(), directory: try DownloadDirectory(root: fixture.audio), managedPolicy: policy)
        do {
            let id = try await queue.enqueue(fixture.request()), events = await queue.events(for: id)
            try await queue.start(); try await pr46Bounded { await gate.ready() }
            let repair = LocalRepair(library: fixture.library), report = try await repair.recheck()
            #expect(report.items.first?.registration == .registered && report.items.first?.temporaryFile == .inUse)
            #expect(report.items.first?.action == .waitForActiveDownload)
            let operation = try await fixture.library.withValidatedDatabase { db in try db.validatedRead {
                try String.fetchOne($0, sql: "SELECT operation_id FROM download_registration_handoffs")
            } }
            let live = OperationID(try #require(operation.flatMap { UUID(uuidString: $0) }))
            #expect(try await repair.cleanRedundantTemporary(live).outcome == .retained(.activeDownload))
            #expect(try repairFiles(fixture.audio) == .init(partials: 1, formals: 1, inodes: 1))
            gate.open(); let finished = try await pr46Report(events)
            #expect(finished.registration?.permitsContinuation == true)
            #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
            await queue.shutdown(); await fixture.cleanup()
        } catch { gate.open(); await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    @Test func unavailableDirectoryKeepsTheNameUntilAccessReturns() async throws {
        let fixture = try await PR46Fixture.make(), residue = try await repairResidue(fixture), repair = LocalRepair(library: fixture.library)
        repairMode(fixture.audio, 0o500)
        #expect(try await repair.cleanRedundantTemporary(residue.operation).outcome == .retained(.storageUnavailable))
        #expect(repairExists(residue.part))
        repairMode(fixture.audio, 0o700)
        #expect(try await repair.cleanRedundantTemporary(residue.operation).outcome == .removed)
        await fixture.cleanup()
    }
}
private struct LiveCommitGate: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    let gate: PR46Gate
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await base.validateRequest(c, permit: permit) }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c, permit: permit, material: material) }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await base.validatePublication(c, permit: permit, plan: plan) }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        let result = try await base.commit(c, permit: permit, plan: plan, copy: copy)
        // close() cancels the reader task, so hold outside that cancellation context.
        await Task.detached { await gate.hold() }.value; return result
    }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c, permit: permit, plan: plan) }
}
#endif
