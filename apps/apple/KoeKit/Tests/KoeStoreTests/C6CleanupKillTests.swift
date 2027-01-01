#if os(macOS)
import Foundation
import Darwin
import Testing
@testable import KoeStore

// A separate process runs the real cleanup and is SIGKILLed while stopped exactly
// before or after the removal. This proves process death only, not power loss.
private enum CleanupKillCase: String, CaseIterable, Sendable {
    case reuseBefore, reuseAfter, publishedBefore, publishedAfter
    var reuse: Bool { self == .reuseBefore || self == .reuseAfter }
    var before: Bool { self == .reuseBefore || self == .publishedBefore }
}
private enum CleanupKillConflict: String, CaseIterable, Sendable { case reusedOriginalDamaged, receiptPathReplaced }

@Suite(.serialized, .storeExecutor) struct C6CleanupKillTests {
    @Test(arguments: CleanupKillCase.allCases)
    private func killedCleanupConvergesToOneRegistrationAndOneFile(value: CleanupKillCase) async throws {
        let scene = try await C6CleanupScene.make(reuse: value.reuse), audio = scene.fixture.audio, bytes = scene.fixture.bytes
        let left = RepairFiles(partials: 1, formals: 1, inodes: value.reuse ? 2 : 1), clean = RepairFiles(partials: 0, formals: 1, inodes: 1)
        let rows = value.reuse ? [1, 1, 2] : [1, 1, 1], inode = try c6CleanupInode(scene.formal)
        #expect(try repairFiles(audio) == left)
        #expect(try Data(contentsOf: scene.formal) == bytes)

        let end = try await scene.child(value.before ? "beforeTemporaryUnlink" : "afterTemporaryUnlink")
        try #require(end.held && end.code == SIGKILL)
        #expect(try repairFiles(audio) == (value.before ? left : clean)) // the kill hit the named side of the removal

        for opening in 1...2 {
            let library = try await scene.reopen(), repair = LocalRepair(library: library)
            #expect(try await repairRows(library) == rows)
            let report = try await repair.recheck(), pending = value.before && opening == 1
            #expect(report.items.map(\.operationID) == (pending ? [scene.operation] : []))
            #expect(report.items.allSatisfy { $0.registration == .registered && $0.formalFile == .verified && $0.action == .cleanRedundantTemporary })
            #expect(report.unattributedTemporaries == 0 && report.unattributedFiles == 0 && !report.registrationStillRefused)
            let result = try await repair.cleanRedundantTemporary(scene.operation)
            #expect(result == .init(operationID: scene.operation, outcome: pending ? .removed : .alreadyClean, directorySynced: true, formalCopyVerifiedAfterwards: true))
            #expect(try repairFiles(audio) == clean)
            #expect(try Data(contentsOf: scene.formal) == bytes)
            #expect(try c6CleanupInode(scene.formal) == inode)
            #expect(try await repairRows(library) == rows)
            #expect(try await c6CleanupTitles(library) == [C6CleanupScene.title])
            await library.close()
        }
    }

    // Proof lost after the kill: neither a reopened library nor another process
    // may finish the removal that the dead one had started.
    @Test(arguments: CleanupKillConflict.allCases)
    private func proofLostAfterTheKillKeepsTheTemporary(conflict: CleanupKillConflict) async throws {
        let reuse = conflict == .reusedOriginalDamaged
        let scene = try await C6CleanupScene.make(reuse: reuse), audio = scene.fixture.audio, bytes = scene.fixture.bytes
        let end = try await scene.child("beforeTemporaryUnlink")
        try #require(end.held && end.code == SIGKILL)
        let formalBytes: Data, reason: LocalRepairRetentionReason
        if reuse {
            formalBytes = Data(repeating: 0, count: bytes.count); reason = .formalCopyUnverified
            try formalBytes.write(to: scene.formal)
        } else {
            formalBytes = bytes; reason = .temporaryConflict // same bytes at the receipt's path, but another object
            let twin = scene.fixture.parent.appendingPathComponent("twin")
            try bytes.write(to: twin, options: .withoutOverwriting)
            try #require(rename(twin.path, scene.part.path) == 0)
        }
        let partInode = try c6CleanupInode(scene.part), kept = RepairFiles(partials: 1, formals: 1, inodes: 2)
        #expect(try repairFiles(audio) == kept)

        let refused = try await scene.child("beforeTemporaryUnlink")
        #expect(!refused.held && refused.code == 4 && refused.output == "C6_CLEANUP_NOT_HELD retained.\(reason.rawValue)\n")
        for _ in 1...2 {
            let library = try await scene.reopen(), repair = LocalRepair(library: library)
            let report = try await repair.recheck()
            #expect(report.items.map(\.operationID) == [scene.operation] && report.items.first?.action == .reviewLocally)
            #expect(try await repair.cleanRedundantTemporary(scene.operation).outcome == .retained(reason))
            #expect(try await repairRows(library) == (reuse ? [1, 1, 2] : [1, 1, 1]))
            await library.close()
            #expect(try repairFiles(audio) == kept)
            #expect(try Data(contentsOf: scene.part) == bytes)
            #expect(try c6CleanupInode(scene.part) == partInode)
            #expect(try Data(contentsOf: scene.formal) == formalBytes)
        }
    }

    @Test func childRefusesUnknownBoundaryAndUnmarkedDirectory() async throws {
        let scene = try await C6CleanupScene.make(reuse: false), left = try repairFiles(scene.fixture.audio)
        let unknown = try await scene.child("anyOtherMoment")
        #expect(!unknown.held && unknown.code == 78 && unknown.output.isEmpty)
        try FileManager.default.removeItem(at: scene.fixture.parent.appendingPathComponent(".koe-c6-cleanup-v1"))
        let unmarked = try await scene.child("beforeTemporaryUnlink")
        #expect(!unmarked.held && unmarked.code == 78 && unmarked.output.isEmpty)
        #expect(try repairFiles(scene.fixture.audio) == left)
    }
}
#endif
