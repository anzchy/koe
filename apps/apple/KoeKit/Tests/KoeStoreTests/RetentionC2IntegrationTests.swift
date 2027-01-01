#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

private final class RetentionC2InspectionHits: @unchecked Sendable {
    private let lock = NSLock()
    private var hits = 0
    func record() { lock.lock(); hits += 1; lock.unlock() }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return hits }
}
private enum RetentionC2Abort: Error { case inspection }

@Suite(.storeExecutor) struct RetentionC2IntegrationTests {
    private func identity(_ fixture: C5RetentionFixture) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: LibraryLayout(root: fixture.root).identityLocation)) as? [String: Any])
    }
    private func writeIdentity(_ value: [String: Any], _ fixture: C5RetentionFixture) throws {
        // Preserve the metadata inode; change only this isolated fixture's bytes.
        let file = try FileHandle(forWritingTo: LibraryLayout(root: fixture.root).identityLocation)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: JSONSerialization.data(withJSONObject: value, options: .sortedKeys))
        try file.synchronize()
    }
    private func seedHistory(_ fixture: C5RetentionFixture) async throws -> [RetentionObservation] {
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        try await fixture.seed(library)
        let store = RetentionObservationStore(library: library)
        try await store.recordDownload(fixture.linkedRecord())
        let rows = [RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent),
                    RetentionObservation(stage: .afterReconnect, evidence: .completeComparableAbsent)]
        for row in rows { try await store.appendObservation(row, for: fixture.registration.attemptID) }
        await library.close()
        return rows
    }

    @Test func legacyUpgradeAndLockedInspectionPreserveQ32History() async throws {
        let fixture = try C5RetentionFixture(), rows = try await seedHistory(fixture)
        var legacy = try identity(fixture)
        legacy["version"] = 1; legacy.removeValue(forKey: "volumeUUID")
        try writeIdentity(legacy, fixture)
        let hits = RetentionC2InspectionHits()
        let hooks = LibraryIdentityTestHooks(inspection: { available in
            #expect(!available, "Shared directory FD checks must hold the release mutex")
            hits.record()
        })
        let library = try await KoeLibrary.open(.openExisting(fixture.root), identityTesting: hooks)
        // Idempotent real registration traverses the strict file inspector.
        _ = try await library.registerCompleteCopy(fixture.registration)
        #expect(hits.count() > 0)
        let store = RetentionObservationStore(library: library)
        let later = RetentionObservation(stage: .readOnlyRecheck, evidence: .unconfirmed)
        try await store.appendObservation(later, for: fixture.registration.attemptID)
        await library.close()
        #expect(try identity(fixture)["version"] as? Int == 2)
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        let history = try await RetentionObservationStore(library: reopened).history(for: fixture.registration.attemptID)
        #expect(history?.record == fixture.linkedRecord())
        #expect(history?.observations == rows + [later])
        #expect(history?.assessment.outcome == .downloadSucceededCardAnomalous)
        #expect(try await reopened.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        await reopened.close()
        let reader = try await fixture.run("queryExisting", attemptID: fixture.registration.attemptID)
        #expect(reader.code == 0 && reader.reply?.status == "found")
        #expect(reader.reply?.history?.record == fixture.linkedRecord())
        #expect(reader.reply?.history?.observations == rows + [later])
        #expect(reader.reply?.history?.assessment.outcome == .downloadSucceededCardAnomalous)
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies)||'|'||(SELECT count(*) FROM retention_observations);") == "1|1|3")
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func historicalMountNumberKeepsHistoryButWrongVolumeRefusesWithoutRewrite() async throws {
        let fixture = try C5RetentionFixture(), rows = try await seedHistory(fixture)
        var value = try identity(fixture)
        for key in ["root", "state", "audio", "lock", "database"] {
            var object = try #require(value[key] as? [String: Any])
            let device = try #require(object["device"] as? NSNumber)
            object["device"] = device.uint64Value ^ 0x0001_0000; value[key] = object
        }
        try writeIdentity(value, fixture)
        let library = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await RetentionObservationStore(library: library).history(for: fixture.registration.attemptID)?.observations == rows)
        await library.close()
        value["volumeUUID"] = UUID().uuidString
        try writeIdentity(value, fixture)
        let layout = LibraryLayout(root: fixture.root)
        let metadata = try Data(contentsOf: layout.identityLocation), database = try Data(contentsOf: layout.databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: layout.identityLocation) == metadata)
        #expect(try Data(contentsOf: layout.databaseLocation) == database)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func abortedInspectionCannotInventLinkedRetentionFactOrRemoveCompleteFile() async throws {
        let fixture = try C5RetentionFixture(), hits = RetentionC2InspectionHits()
        let hooks = LibraryIdentityTestHooks(inspection: { available in
            #expect(!available); hits.record(); throw RetentionC2Abort.inspection
        })
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: hooks)
        let path = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try fixture.bytes.write(to: path, options: .withoutOverwriting)
        await #expect(throws: StoreIssue.storageUnavailable) { _ = try await library.registerCompleteCopy(fixture.registration) }
        #expect(hits.count() == 1)
        let store = RetentionObservationStore(library: library)
        await #expect(throws: StoreIssue.invalidRequest) { try await store.recordDownload(fixture.linkedRecord()) }
        #expect(try await store.history(for: fixture.registration.attemptID) == nil)
        #expect(try await library.registration(for: fixture.registration.operationID) == nil)
        await library.close()
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies)||'|'||(SELECT count(*) FROM retention_download_facts);") == "0|0|0")
        #expect(try Data(contentsOf: path) == fixture.bytes)
    }
}
#endif
