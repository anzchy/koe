#if os(macOS)
import Foundation
import Dispatch
import Darwin
import CryptoKit
import Testing
import KoeStore
import KoeDownload

struct C5ProcessRequest: Encodable {
    let action: String
    let root: ManagedLibraryRoot
    let record: RetentionDownloadRecord?
    let observations: [RetentionObservation]
    let attemptID: AttemptID
    let registration: CompleteCopyRegistration?
    let completeInput: URL?
}
struct C5ProcessReply: Decodable {
    let status: String
    let issue: StoreIssue?
    let history: RetentionHistory?
}
struct C5ProcessResult {
    let code: Int32
    let reply: C5ProcessReply?
    let output: Data
    let diagnostic: Data
}
enum C5FixtureIssue: Error { case helperNotBuilt, processDeadline, sqliteFailure }

// A new fixture owns only its unique marked temporary directory. No default or
// previously existing user library is discovered by either tests or helper.
final class C5RetentionFixture {
    let sandbox: URL
    let root: ManagedLibraryRoot
    let input: URL
    let bytes: Data
    let registration: CompleteCopyRegistration
    var executable: URL {
        var package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<2 { package.deleteLastPathComponent() }
        return package.appendingPathComponent(".build/debug/RetentionProcessHarness")
    }
    init() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("koe-c5-retention-\(UUID())")
            .standardizedFileURL.resolvingSymlinksInPath()
        let root = try ManagedLibraryRoot(location: sandbox.appendingPathComponent("library"), libraryID: LibraryID())
        let input = sandbox.appendingPathComponent("complete-synthetic-input.ogg")
        let payload = Array("C5_SYNTHETIC_RETENTION_CONTAINER".utf8)
        var page = [UInt8](repeating: 0, count: 27)
        page.replaceSubrange(0..<4, with: Array("OggS".utf8)); page[5] = 6
        page.replaceSubrange(14..<18, with: [17,34,51,68]); page[26] = 1
        page += [UInt8(payload.count)] + payload
        let crc = DownloadOgg.pageChecksum(page)
        for index in 0..<4 { page[22+index] = UInt8(truncatingIfNeeded: crc >> (index*8)) }
        let bytes = Data(page)
        try DownloadOgg.validate(bytes)
        let copy = CopyID(), digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let registration = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-C5-ALPHA", originalName: "synthetic-c5-entry",
                                    recordedTime: "20260101000000", byteCount: UInt64(bytes.count)),
            copy: LibraryCopy(id: copy, relativePath: try ManagedRelativePath("audio/" + copy.rawValue.uuidString.lowercased() + ".ogg"),
                              byteCount: UInt64(bytes.count), sha256: digest, evidence: .p1StrictOgg), title: "synthetic-c5-title")
        self.sandbox = sandbox; self.root = root; self.input = input
        self.bytes = bytes; self.registration = registration
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("c5-isolated-retention-fixture-v1".utf8).write(to: sandbox.appendingPathComponent(".koe-c5-retention-fixture-v1"), options: .withoutOverwriting)
        try bytes.write(to: input, options: .withoutOverwriting)
    }
    deinit { try? FileManager.default.removeItem(at: sandbox) }
    func linkedRecord() -> RetentionDownloadRecord {
        RetentionDownloadRecord(attemptID: registration.attemptID, download: .completeCopySaved,
                                recordingID: registration.recordingID, copyID: registration.copy.id)
    }
    func seed(_ library: KoeLibrary) async throws {
        let destination = root.location.appendingPathComponent(registration.copy.relativePath.value)
        try bytes.write(to: destination, options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(registration)
    }
    func run(_ action: String, record: RetentionDownloadRecord? = nil,
             observations: [RetentionObservation] = [], attemptID: AttemptID,
             withRegistration: Bool = false) async throws -> C5ProcessResult {
        let executable = self.executable, sandbox = self.sandbox
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw C5FixtureIssue.helperNotBuilt }
        let request = sandbox.appendingPathComponent("\(UUID()).request.json")
        let response = sandbox.appendingPathComponent("\(UUID()).response.json")
        let value = C5ProcessRequest(action: action, root: root, record: record, observations: observations,
                                     attemptID: attemptID, registration: withRegistration ? registration : nil,
                                     completeInput: withRegistration ? input : nil)
        try JSONEncoder().encode(value).write(to: request, options: .withoutOverwriting)
        return try await StoreTestBlocking.run {
            let process = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
            process.executableURL = executable
            process.arguments = ["--c5-retention-test-v1", sandbox.path, request.path, response.path]
            process.standardOutput = output; process.standardError = errors
            process.terminationHandler = { _ in ended.signal() }
            try process.run()
            guard ended.wait(timeout: .now() + 8) == .success else {
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                throw C5FixtureIssue.processDeadline
            }
            let data = try? Data(contentsOf: response)
            return C5ProcessResult(code: process.terminationStatus,
                reply: data.flatMap { try? JSONDecoder().decode(C5ProcessReply.self, from: $0) },
                output: output.fileHandleForReading.readDataToEndOfFile(),
                diagnostic: errors.fileHandleForReading.readDataToEndOfFile())
        }
    }
    // Read-only SQL is a secondary oracle for migration and row counts, never
    // a substitute for the independently reopened public API assertions.
    func sql(_ query: String) async throws -> String {
        let database = LibraryLayout(root: root).databaseLocation
        return try await StoreTestBlocking.run {
            let process = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = ["-readonly", database.path, query]
            process.standardOutput = output; process.standardError = errors
            process.terminationHandler = { _ in ended.signal() }
            try process.run()
            guard ended.wait(timeout: .now() + 5) == .success else {
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                throw C5FixtureIssue.processDeadline
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0 else { throw C5FixtureIssue.sqliteFailure }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

@Suite(.storeExecutor) struct RetentionObservationProcessTests {
    @Test func markedFixtureHelperUsesPublicPrepareAndCreatesGenuineSQLite() async throws {
        let fixture = try C5RetentionFixture()
        let prepared = try await fixture.run("prepareNew", attemptID: AttemptID())
        #expect(prepared.code == 0 && prepared.reply?.status == "prepared" && prepared.reply?.issue == nil)
        #expect(prepared.output == Data("C5_RETENTION_HELPER_COMPLETE\n".utf8))
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation).prefix(16)
                == Data("SQLite format 3\u{0}".utf8))
        #expect(try await fixture.sql("SELECT identifier FROM business_migrations WHERE sequence=3;") == "c5.retention-observations.v1")
    }

    @Test(arguments: [RetentionVisibleOutcome.downloadSucceeded, .downloadSucceededCardUnconfirmed,
                      .downloadSucceededCardAnomalous, .downloadSucceededOriginalAbsent, .downloadFailed])
    func fiveVisibleResultsSurviveWriterExitAndIndependentPublicReader(_ expected: RetentionVisibleOutcome) async throws {
        let fixture = try C5RetentionFixture(), attempt = AttemptID()
        let fact: RetentionDownloadFact = expected == .downloadFailed ? .noCompleteCopy : .completeCopySaved
        let rows: [RetentionObservation]
        switch expected {
        case .downloadSucceeded, .downloadFailed:
            rows = [.init(stage: .afterDownload, evidence: .completeComparablePresent)]
        case .downloadSucceededCardUnconfirmed:
            rows = [.init(stage: .afterDownload, evidence: .unconfirmed)]
        case .downloadSucceededCardAnomalous:
            rows = [.init(stage: .afterDownload, evidence: .completeComparablePresent),
                    .init(stage: .afterReconnect, evidence: .completeComparableAbsent)]
        case .downloadSucceededOriginalAbsent:
            rows = [.init(stage: .afterDownload, evidence: .completeComparableAbsent)]
        }
        let record = RetentionDownloadRecord(attemptID: attempt, download: fact)
        let writer = try await fixture.run("writeNew", record: record, observations: rows, attemptID: attempt)
        #expect(writer.code == 0 && writer.reply?.status == "found")
        // Even RED's refusal must not skip the independent public reader.
        let reader = try await fixture.run("queryExisting", attemptID: attempt)
        #expect(reader.code == 0 && reader.reply?.status == "found")
        #expect(reader.reply?.history?.record == record)
        #expect(reader.reply?.history?.observations == rows)
        #expect(reader.reply?.history?.assessment.outcome == expected)
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation).prefix(16)
                == Data("SQLite format 3\u{0}".utf8))
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies);") == "0|0")
    }

    @Test func q32ReliablePairAndLaterUnknownSurviveThreeSeparateProcesses() async throws {
        let fixture = try C5RetentionFixture(), attempt = AttemptID()
        let first = RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent)
        let second = RetentionObservation(stage: .afterReconnect, evidence: .completeComparableAbsent)
        let last = RetentionObservation(stage: .readOnlyRecheck, evidence: .unconfirmed)
        let writer = try await fixture.run("writeNew", record: .init(attemptID: attempt, download: .completeCopySaved),
                                     observations: [first, second], attemptID: attempt)
        let recheck = try await fixture.run("appendExisting", observations: [last], attemptID: attempt)
        let reader = try await fixture.run("queryExisting", attemptID: attempt)
        #expect(writer.code == 0 && recheck.code == 0 && reader.code == 0)
        #expect(reader.reply?.history?.observations == [first, second, last])
        #expect(reader.reply?.history?.assessment.outcome == .downloadSucceededCardAnomalous)
        #expect(reader.reply?.history?.record.download == .completeCopySaved)
        #expect(try await fixture.sql("SELECT count(*) FROM retention_observations;") == "3")
    }

    @Test func readOnlyRecheckPreservesRegisteredSyntheticCopyAndAllRecordCounts() async throws {
        let fixture = try C5RetentionFixture(), record = fixture.linkedRecord()
        let first = RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent)
        let check = RetentionObservation(stage: .readOnlyRecheck, evidence: .unconfirmed)
        let writer = try await fixture.run("writeNew", record: record, observations: [first],
                                     attemptID: record.attemptID, withRegistration: true)
        let recheck = try await fixture.run("appendExisting", observations: [check], attemptID: record.attemptID)
        let reader = try await fixture.run("queryExisting", attemptID: record.attemptID)
        #expect(writer.code == 0 && recheck.code == 0 && reader.code == 0)
        #expect(reader.reply?.history?.record == record)
        #expect(reader.reply?.history?.observations == [first, check])
        #expect(try await fixture.sql("SELECT (SELECT count(*) FROM logical_recordings)||'|'||(SELECT count(*) FROM local_copies)||'|'||(SELECT count(*) FROM retention_download_facts);") == "1|1|1")
        let copy = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        #expect(try Data(contentsOf: copy) == fixture.bytes)
        #expect(try Data(contentsOf: fixture.input) == fixture.bytes)
    }

    @Test func duplicateObservationAcrossProcessesIsIdempotentAndConflictKeepsOriginal() async throws {
        let fixture = try C5RetentionFixture(), attempt = AttemptID()
        let observation = RetentionObservation(stage: .afterDownload, evidence: .completeComparablePresent)
        let writer = try await fixture.run("writeNew", record: .init(attemptID: attempt, download: .completeCopySaved),
                                     observations: [observation], attemptID: attempt)
        let duplicate = try await fixture.run("appendExisting", observations: [observation], attemptID: attempt)
        let conflict = RetentionObservation(id: observation.id, stage: .afterReconnect, evidence: .unconfirmed)
        let refused = try await fixture.run("appendExisting", observations: [conflict], attemptID: attempt)
        let reader = try await fixture.run("queryExisting", attemptID: attempt)
        #expect(writer.code == 0 && duplicate.code == 0 && reader.code == 0)
        #expect(refused.code == 2 && refused.reply?.issue == .operationConflict)
        #expect(reader.reply?.history?.observations == [observation])
        #expect(try await fixture.sql("SELECT count(*) FROM retention_observations;") == "1")
    }

    @Test func hostHelperRejectsUnmarkedFixtureBeforeCreatingLibrary() async throws {
        let fixture = try C5RetentionFixture()
        try FileManager.default.removeItem(at: fixture.sandbox.appendingPathComponent(".koe-c5-retention-fixture-v1"))
        let refused = try await fixture.run("prepareNew", attemptID: AttemptID())
        #expect(refused.code == 64)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
        #expect(refused.reply == nil)
    }
}
#endif
