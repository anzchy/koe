#if os(macOS)
import Foundation
import Testing
import KoeStore

@Suite(.storeExecutor) struct RetentionObservationPersistenceTests {
    @Test func publicPrepareAppliesRealC2ThenC5SchemaAndKeepsFormatOne() async throws {
        let fixture = try C5RetentionFixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        try await store.prepare()
        try await store.prepare() // genuine migration idempotence, not a fake DDL in the test
        await library.close()
        #expect(try await fixture.sql("PRAGMA user_version;") == "1")
        #expect(try await fixture.sql("SELECT group_concat(identifier,'|') FROM (SELECT identifier FROM business_migrations ORDER BY sequence);")
                == "c1.initial.v1|c2.download-registration.v1|c5.retention-observations.v1")
        #expect(try await fixture.sql("SELECT group_concat(name,'|') FROM pragma_table_info('retention_download_facts');")
                == "attempt_id|physical_result|recording_id|copy_id")
        #expect(try await fixture.sql("SELECT group_concat(name,'|') FROM pragma_table_info('retention_observations');")
                == "sequence|observation_id|attempt_id|stage|evidence")
        #expect(try await fixture.sql("SELECT length(checksum) FROM business_migrations WHERE sequence=3;") == "64")
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies)||'|'||(SELECT count(*) FROM retention_download_facts)||'|'||(SELECT count(*) FROM retention_observations);") == "0|0|0|0")
    }

    @Test func savedPendingRegistrationStaysSavedWithoutInventingAnAssociation() async throws {
        let fixture = try C5RetentionFixture(), attempt = AttemptID()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        let record = RetentionDownloadRecord(attemptID: attempt, download: .completeCopySaved)
        try await store.recordDownload(record)
        let observation = RetentionObservation(stage: .afterDownload, evidence: .unconfirmed)
        try await store.appendObservation(observation, for: attempt)
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        let value = try await RetentionObservationStore(library: reopened).history(for: attempt)
        #expect(value?.record == record)
        #expect(value?.observations == [observation])
        #expect(value?.assessment.outcome == .downloadSucceededCardUnconfirmed)
        #expect(value?.record.recordingID == nil && value?.record.copyID == nil)
        await reopened.close()
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies);") == "0|0")
    }

    @Test func repeatedRecordAndObservationAreIdempotentWhileImmutablePayloadConflictRejects() async throws {
        let fixture = try C5RetentionFixture(), attempt = AttemptID()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        let record = RetentionDownloadRecord(attemptID: attempt, download: .completeCopySaved)
        try await store.recordDownload(record)
        try await store.recordDownload(record)
        let observation = RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent)
        try await store.appendObservation(observation, for: attempt)
        try await store.appendObservation(observation, for: attempt)
        do {
            try await store.recordDownload(.init(attemptID: attempt, download: .noCompleteCopy))
            Issue.record("An existing physical saved fact must not be downgraded")
        } catch { #expect(error as? StoreIssue == .operationConflict) }
        do {
            try await store.appendObservation(.init(id: observation.id, stage: .afterReconnect, evidence: .completeComparableAbsent), for: attempt)
            Issue.record("The same observation ID cannot be reassigned a different payload")
        } catch { #expect(error as? StoreIssue == .operationConflict) }
        let value = try await store.history(for: attempt)
        #expect(value?.record == record)
        #expect(value?.observations == [observation])
        await library.close()
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM retention_download_facts)||'|'||(SELECT count(*) FROM retention_observations);") == "1|1")
    }

    @Test func observationIDCannotBeReusedForADifferentAttempt() async throws {
        let fixture = try C5RetentionFixture(), first = AttemptID(), second = AttemptID()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        try await store.recordDownload(.init(attemptID: first, download: .completeCopySaved))
        try await store.recordDownload(.init(attemptID: second, download: .noCompleteCopy))
        let observation = RetentionObservation(stage: .afterDownload, evidence: .unconfirmed)
        try await store.appendObservation(observation, for: first)
        do {
            try await store.appendObservation(observation, for: second)
            Issue.record("A stable observation identity cannot move between attempts")
        } catch { #expect(error as? StoreIssue == .operationConflict) }
        #expect(try await store.history(for: first)?.observations == [observation])
        #expect(try await store.history(for: second)?.observations == [])
        await library.close()
    }

    @Test func unknownAttemptRecheckRejectsWithoutCreatingAnyPhysicalOrLogicalRows() async throws {
        let fixture = try C5RetentionFixture(), attempt = AttemptID()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        try await store.prepare()
        do {
            try await store.appendObservation(.init(stage: .readOnlyRecheck, evidence: .unconfirmed), for: attempt)
            Issue.record("A read-only recheck cannot invent a download attempt")
        } catch { #expect(error as? StoreIssue == .notFound) }
        do {
            #expect(try await store.history(for: attempt) == nil)
        } catch { Issue.record("An unknown attempt should be absent, not an implementation or storage error") }
        await library.close()
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies)||'|'||(SELECT count(*) FROM retention_download_facts)||'|'||(SELECT count(*) FROM retention_observations);") == "0|0|0|0")
    }

    @Test func linkedSavedFactRequiresActualMatchingRegisteredCopyAndRechecksPreserveIt() async throws {
        let fixture = try C5RetentionFixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        try await fixture.seed(library)
        let store = RetentionObservationStore(library: library), record = fixture.linkedRecord()
        try await store.recordDownload(record)
        let first = RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent)
        let last = RetentionObservation(stage: .readOnlyRecheck, evidence: .unconfirmed)
        try await store.appendObservation(first, for: record.attemptID)
        try await store.appendObservation(last, for: record.attemptID)
        #expect(try await store.history(for: record.attemptID)?.record == record)
        #expect(try await library.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        do {
            try await store.recordDownload(.init(attemptID: AttemptID(), download: .completeCopySaved,
                                                 recordingID: RecordingID(), copyID: fixture.registration.copy.id))
            Issue.record("Retention association must not attach another recording's physical copy")
        } catch { #expect(error as? StoreIssue == .invalidRequest) }
        await library.close()
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies)||'|'||(SELECT count(*) FROM retention_download_facts);") == "1|1|1")
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func invalidHalfAssociationDoesNotCreateARetentionResult() async throws {
        let fixture = try C5RetentionFixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        try await store.prepare()
        do {
            try await store.recordDownload(.init(attemptID: AttemptID(), download: .completeCopySaved, recordingID: RecordingID()))
            Issue.record("An association must be either absent or contain both exact record and copy IDs")
        } catch { #expect(error as? StoreIssue == .invalidRequest) }
        await library.close()
        #expect(try await fixture.sql("SELECT count(*) FROM retention_download_facts;") == "0")
    }

    @Test func closedLibraryRefusesRetentionOperationsWithoutReopeningAnything() async throws {
        let fixture = try C5RetentionFixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let store = RetentionObservationStore(library: library)
        await library.close()
        do {
            try await store.recordDownload(.init(attemptID: AttemptID(), download: .completeCopySaved))
            Issue.record("Closed library must not reopen its database implicitly")
        } catch { #expect(error as? StoreIssue == .closed) }
        do {
            _ = try await store.history(for: AttemptID())
            Issue.record("Closed library must not return an invented empty result")
        } catch { #expect(error as? StoreIssue == .closed) }
    }
}
#endif
