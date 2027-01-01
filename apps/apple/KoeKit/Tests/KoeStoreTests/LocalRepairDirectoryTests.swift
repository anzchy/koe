#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeDownload
@testable import KoeStore

private enum DirectoryFault: String, CaseIterable, Sendable { case libraryGone, audioGone, audioReplaced, audioSymlink, stateGone }

@Suite(.storeExecutor) struct LocalRepairDirectoryTests {
    // C1's guards stay the only authority: repair refuses, creates nothing, and
    // works again on the same library once the original location is back.
    @Test(arguments: DirectoryFault.allCases)
    private func movedReplacedOrLinkedDirectoryIsRefusedAndNeverRebuilt(fault: DirectoryFault) async throws {
        let fixture = try await PR46Fixture.make(), residue = try await repairResidue(fixture), repair = LocalRepair(library: fixture.library)
        let root = fixture.reference.location, held = fixture.parent.appendingPathComponent("held")
        let victim: URL
        switch fault {
        case .libraryGone: victim = root
        case .stateGone: victim = root.appendingPathComponent("state")
        default: victim = fixture.audio
        }
        guard rename(victim.path, held.path) == 0 else { throw RepairSetupFailure() }
        if fault == .audioReplaced { try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        if fault == .audioSymlink { try FileManager.default.createSymbolicLink(at: victim, withDestinationURL: held) }
        var issues: [StoreIssue] = []
        for attempt in 0..<3 {
            do {
                switch attempt {
                case 0: _ = try await repair.inspect()
                case 1: _ = try await repair.recheck()
                default: _ = try await repair.cleanRedundantTemporary(residue.operation)
                }
                Issue.record("repair accepted an unproven location")
            } catch { issues.append(try #require(error as? StoreIssue)) }
        }
        #expect(issues.count == 3 && issues.allSatisfy { LibraryFault(issue: $0).guidance == .restoreLibraryLocation })
        if fault == .audioReplaced { #expect(try FileManager.default.contentsOfDirectory(atPath: victim.path).isEmpty) }
        else if fault != .audioSymlink { #expect(!repairExists(victim)) } // nothing silently recreated
        if fault == .audioReplaced { #expect(rmdir(victim.path) == 0) }
        if fault == .audioSymlink { #expect(unlink(victim.path) == 0) }
        guard rename(held.path, victim.path) == 0 else { throw RepairSetupFailure() }
        #expect(try repairFiles(fixture.audio) == .init(partials: 1, formals: 1, inodes: 1))
        #expect(try await repair.cleanRedundantTemporary(residue.operation).outcome == .removed)
        await fixture.cleanup()
    }

    @Test func storageThatIsStillRefusingWritesIsReportedInsteadOfLookingRepaired() async throws {
        let fixture = try await PR46Fixture.make(), state = fixture.reference.location.appendingPathComponent("state")
        defer { _ = chmod(state.path, 0o700) }
        let run = try await repairDownload(fixture, observer: { phase, _ in if phase == .directorySynced { repairMode(state, 0o500) } })
        #expect(run.report.attemptCopyFact == .savedRegistrationUnconfirmed)
        let repair = LocalRepair(library: fixture.library), blocked = try await repair.recheck()
        #expect(blocked.registrationStillRefused && blocked.items.first?.action == .recheckLocally)
        #expect(try await repairRows(fixture.library) == [0, 0, 0])
        repairMode(state, 0o700)
        let restored = try await repair.recheck()
        #expect(!restored.registrationStillRefused && restored.items.first?.registration == .registered)
        #expect(try await repairRows(fixture.library) == [1, 1, 1])
        await fixture.cleanup()
    }

    // The formal name was linked but its directory sync failed. Registration must
    // wait until that sync really succeeds, even though the bytes already verify.
    @Test func linkedNameIsNotRegisteredBeforeItsDirectorySyncSucceeds() async throws {
        let fixture = try await PR46Fixture.make(), audio = fixture.audio
        defer { _ = chmod(audio.path, 0o700) }
        _ = try await repairDownload(fixture, observer: { phase, _ in if phase == .linkedBeforeUnlink { repairMode(audio, 0o500) } })
        let repair = LocalRepair(library: fixture.library)
        await #expect(throws: StoreIssue.storageUnavailable) { _ = try await repair.recheck() } // still not writable
        repairMode(audio, 0o700)
        let refused = try await fixture.library.withValidatedDatabase { try $0.localRepairRecheck(synchronize: { _ in throw DownloadIssue.storageFailure }) }
        #expect(refused.registrationStillRefused && refused.items.first?.action == .recheckLocally)
        #expect(try await repairRows(fixture.library) == [0, 0, 0])
        #expect(try await repair.recheck().items.first?.registration == .registered)
        #expect(try await repairRows(fixture.library) == [1, 1, 1])
        await fixture.cleanup()
    }

    @Test func reportsAndFaultRecordsCarryNoPathNameSerialOrRawError() async throws {
        let fixture = try await PR46Fixture.make(), residue = try await repairResidue(fixture), repair = LocalRepair(library: fixture.library)
        let report = try await repair.inspect(), result = try await repair.cleanRedundantTemporary(residue.operation)
        #expect(report.items.count == 1)
        let fault = DownloadStorageFaultRecord(attemptID: UUID(), stage: .publication, cause: .unclassified, injected: false)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let texts = [try encoder.encode(report), try encoder.encode(result), try encoder.encode(fault)].map { String(decoding: $0, as: UTF8.self) }
        for text in texts {
            for secret in ["/", ".partial-", ".ogg", "SYNTHETIC-PR46", "synthetic-pr46", "Error Domain", fixture.parent.lastPathComponent] { #expect(!text.contains(secret)) }
        }
        await fixture.cleanup()
    }
}
#endif
