#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing
@testable import KoeStore
@testable import KoeTestSupport

private enum C1SQLHarnessIssue: Error { case sqliteToolUnavailable, launchFailure, deadline }
private struct C1SQLResult: Sendable { let code: Int32; let output: Data; let busy: Bool; let workerWasMainThread: Bool }
private func c1SQL(_ database: URL, _ statement: String) async throws -> C1SQLResult {
    let result = try await StoreTestBlocking.run { try c1SQLBlocking(database, statement) }
    print("STORE_PARENT_SQL_RETURN workerMain=\(result.workerWasMainThread) joined=true eof=true")
    return result
}
// Exact exception: actualGRDBTransactionKeepsSecondProcessBusyBeforeAndAfterValidation's
// synchronous registration observer, restricted to its two final-validation events.
private func c1SQLBlocking(_ database: URL, _ statement: String) throws -> C1SQLResult {
    let tool = URL(fileURLWithPath: "/usr/bin/sqlite3")
    guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw C1SQLHarnessIssue.sqliteToolUnavailable }
    let sandbox = database.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let observed = try StoreParentProcessSupport.runBlocking(.init(executable: tool,
        arguments: ["-batch", "-noheader", database.path, statement], sandbox: sandbox, seconds: 5))
    let error = String(decoding: observed.stderr, as: UTF8.self)
    // A single BEGIN preserves the original BUSY error. Process exit closes
    // SQLite and releases an acquired, no-write transaction before returning.
    let busy = observed.status != 0 && error.contains("database is locked")
    return C1SQLResult(code: observed.status, output: observed.stdout, busy: busy, workerWasMainThread: observed.workerWasMainThread)
}
private final class C1ObservedBoundaries: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [(LibraryRegistrationObservation, Int32)] = []
    func append(_ event: LibraryRegistrationObservation, _ code: Int32) {
        lock.lock(); defer { lock.unlock() }; results.append((event, code))
    }
    func snapshot() -> [(LibraryRegistrationObservation, Int32)] {
        lock.lock(); defer { lock.unlock() }; return results
    }
}

@Suite struct KoeStoreTransactionBoundaryTests {
    @Test func actualGRDBTransactionKeepsSecondProcessBusyBeforeAndAfterValidation() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
            let database = LibraryLayout(root: fixture.root).databaseLocation, observed = C1ObservedBoundaries()
            let idle = try await c1SQL(database, "PRAGMA busy_timeout=0; BEGIN IMMEDIATE;")
            let validControl = idle.code == 0 || idle.busy
            #expect(validControl) // some platform VFSes also retain locks while idle
            print("C1_F2 idle=" + (idle.busy ? "busy" : (idle.code == 0 ? "available" : "setup_failure")))
            await library.observeRegistrationForTesting { event in
                guard event == .transactionBeforeFinalValidation || event == .transactionAfterFinalValidation else { return }
                // Real KoeStore/GRDB transaction has inserted rows. Raw SQLite
                // child deliberately does not take the app's writer.lock.
                let phase = CIAttributionProbe.begin(event == .transactionBeforeFinalValidation ? .txnBefore : .txnAfter)
                let result = try? c1SQLBlocking(database, "PRAGMA busy_timeout=0; BEGIN IMMEDIATE;")
                CIAttributionProbe.finish(phase)
                observed.append(event, result?.busy == true ? 1 : (result?.code == 0 ? 0 : -999))
            }
            let registered = try await library.registerCompleteCopy(fixture.registration)
            let outcomes = observed.snapshot()
            for (event, value) in outcomes {
                let boundary = event == .transactionBeforeFinalValidation ? "before" : "after"
                let outcome = value == 1 ? "busy" : (value == 0 ? "available" : "setup_failure")
                print("C1_F2 boundary=" + boundary + " outcome=" + outcome)
            }
            #expect(outcomes.count == 2)
            #expect(outcomes.first?.0 == .transactionBeforeFinalValidation && outcomes.last?.0 == .transactionAfterFinalValidation)
            let realSQLiteBusyBothTimes = outcomes.count == 2 && outcomes.allSatisfy { $0.1 == 1 }
            #expect(realSQLiteBusyBothTimes)
            let committed = try await library.registration(for: fixture.registration.operationID) == registered
            #expect(committed)
            await library.close()
            let released = try await c1SQL(database, "PRAGMA busy_timeout=0; BEGIN IMMEDIATE;").code == 0
            #expect(released)
            // A pass is useful NOT_REPRODUCED evidence for F2 on this exact VFS,
            // not permission to claim the static POSIX argument was reproduced.
        } catch { await library.close(); throw error }
    }

    @Test func postCommitMetadataChangeCannotTurnACommittedRegistrationIntoFailure() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            let file = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
            try fixture.bytes.write(to: file, options: .withoutOverwriting)
            let observed = C1ObservedBoundaries()
            await library.observeRegistrationForTesting { event in
                guard event == .committedBeforeFileRevalidation else { return }
                do {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
                    observed.append(event, 0)
                } catch { observed.append(event, -999) }
            }
            var returned: RegisteredRecording? = nil
            var rejected: StoreIssue? = nil
            do { returned = try await library.registerCompleteCopy(fixture.registration) }
            catch { rejected = error as? StoreIssue ?? .storageUnavailable }
            let mutatedAtActualCommitBoundary = observed.snapshot().contains { $0.0 == .committedBeforeFileRevalidation && $0.1 == 0 }
            #expect(mutatedAtActualCommitBoundary)
            let committed = try await library.registration(for: fixture.registration.operationID)
            #expect(committed != nil)
            let uniqueCommittedOutcome = returned == committed && rejected == nil
            #expect(uniqueCommittedOutcome)
            let intact = (try? Data(contentsOf: file)) == fixture.bytes
            #expect(intact)
            await library.close()
            let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
            let durable = try await reopened.registration(for: fixture.registration.operationID) == committed
            #expect(durable)
            await reopened.close()
        } catch { await library.close(); throw error }
    }

    @Test func registryOrderRepeatsConflictsRollbackAndReopenUseActualPublicOperations() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let second = LibraryMigrationRegistration(identifier: "synthetic.registry.2", owner: "SyntheticC1", sequence: 2)
        let third = LibraryMigrationRegistration(identifier: "synthetic.registry.3", owner: "SyntheticC1", sequence: 3)
        let fourth = LibraryMigrationRegistration(identifier: "synthetic.registry.4", owner: "OriginalUncommittedOwner", sequence: 4)
        let sixth = LibraryMigrationRegistration(identifier: "synthetic.registry.6", owner: "SyntheticC1", sequence: 6)
        do {
            try await library.registerMigrations([second, third]); try await library.registerMigrations([second, third])
            await #expect(throws: StoreIssue.operationConflict) { try await library.registerMigrations([sixth]) }
            await #expect(throws: StoreIssue.operationConflict) {
                try await library.registerMigrations([.init(identifier: second.identifier, owner: "ConflictingOwner", sequence: 2)])
            }
            await #expect(throws: StoreIssue.operationConflict) { try await library.registerMigrations([fourth, sixth]) }
            // If step4 escaped the failed transaction, the different owner below
            // conflicts. Success proves rollback without private table inspection.
            let committedFourth = LibraryMigrationRegistration(identifier: fourth.identifier, owner: "CommittedAfterRollback", sequence: 4)
            try await library.registerMigrations([committedFourth])
            await library.close()
            let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
            do {
                let fifth = LibraryMigrationRegistration(identifier: "synthetic.registry.5", owner: "SyntheticC1", sequence: 5)
                // This MUST be first after reopen: a volatile registry restarted
                // at1 cannot accept5. Re-registering2..4 first would mask loss.
                try await reopened.registerMigrations([fifth])
                try await reopened.registerMigrations([second, third, committedFourth, fifth])
                await #expect(throws: StoreIssue.operationConflict) { try await reopened.registerMigrations([fourth]) }
                await reopened.close()
            } catch { await reopened.close(); throw error }
            let version = try await c1SQL(LibraryLayout(root: fixture.root).databaseLocation, "PRAGMA user_version;")
            let remainsRealV1 = version.code == 0 && String(decoding: version.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            #expect(remainsRealV1) // declarations are not an invented applied v2
        } catch { await library.close(); throw error }
    }

    @Test func unsupportedFutureUserVersionRefusesWithoutChangingExactDatabaseBytes() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let file = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try fixture.bytes.write(to: file, options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(fixture.registration)
        await library.close()
        let database = LibraryLayout(root: fixture.root).databaseLocation
        let changed = try await c1SQL(database, "PRAGMA user_version=2;").code == 0
        #expect(changed)
        let futureBytes = try Data(contentsOf: database)
        await #expect(throws: StoreIssue.unsupportedVersion) { try await KoeLibrary.open(.openExisting(fixture.root)) }
        let unchanged = try Data(contentsOf: database) == futureBytes
        #expect(unchanged)
        let audioKept = try Data(contentsOf: file) == fixture.bytes
        #expect(audioKept)
    }
}
#endif
