#if os(macOS)
import Foundation
import Dispatch
import Darwin
import CryptoKit
import Testing
import KoeStore
import KoeDownload

private enum C1HarnessIssue: Error { case helperNotBuilt, ioFailure, processDeadline }
private struct C1Request: Codable {
    let action: String
    let root: ManagedLibraryRoot
    let registration: CompleteCopyRegistration?
    let completeInput: URL?
    let recordingID: RecordingID?
    let operationID: OperationID?
    let rawRelativePath: String?
}
private struct C1Reply: Decodable {
    let status: String
    let issue: StoreIssue?
    let record: RegisteredRecording?
    let candidateCount: Int?
}
private struct C1Result {
    let code: Int32
    let output: Data
    let diagnostic: Data
    let reply: C1Reply?
}
// The only unchecked transfer is a lock-protected pipe buffer used by Foundation's
// Sendable readability callback. Process itself stays on its owning test thread.
private final class C1PipeCapture: @unchecked Sendable {
    let lock = NSLock()
    private var bytes = Data()
    func append(_ data: Data) { lock.lock(); defer { lock.unlock() }; bytes.append(data) }
    func snapshot() -> Data { lock.lock(); defer { lock.unlock() }; return bytes }
}
private final class C1Child {
    let process = Process()
    let input = Pipe(), output = Pipe(), errors = Pipe()
    let ended = DispatchSemaphore(value: 0), readable = DispatchSemaphore(value: 0), eof = DispatchSemaphore(value: 0)
    let captured = C1PipeCapture()
    let response: URL
    init(executable: URL, sandbox: URL, request: URL, response: URL) throws {
        self.response = response
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw C1HarnessIssue.helperNotBuilt }
        process.executableURL = executable
        process.arguments = ["--store-test-v1", sandbox.path, request.path, response.path]
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        let captured = self.captured, readable = self.readable, eof = self.eof, ended = self.ended
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            captured.append(bytes); readable.signal()
            if bytes.isEmpty { handle.readabilityHandler = nil; eof.signal() }
        }
        process.terminationHandler = { _ in ended.signal(); readable.signal() }
        do {
            try process.run()
            try input.fileHandleForReading.close(); try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
        } catch { output.fileHandleForReading.readabilityHandler = nil; throw C1HarnessIssue.ioFailure }
    }
    deinit {
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
    }
    func ready() -> Bool {
        // One bounded process rendezvous, no sleeps/polling until it happens.
        _ = readable.wait(timeout: .now() + 5)
        return captured.snapshot().starts(with: Data("C1_HELPER_READY\n".utf8)) && process.isRunning
    }
    func release() { try? input.fileHandleForWriting.write(contentsOf: Data([10])); try? input.fileHandleForWriting.close() }
    func killHolder() -> Bool { process.isRunning && Darwin.kill(process.processIdentifier, SIGKILL) == 0 }
    func finish() throws -> C1Result {
        guard ended.wait(timeout: .now() + 5) == .success else {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            throw C1HarnessIssue.processDeadline
        }
        _ = eof.wait(timeout: .now() + 2)
        let reply = (try? Data(contentsOf: response)).flatMap { try? JSONDecoder().decode(C1Reply.self, from: $0) }
        return C1Result(code: process.terminationStatus, output: captured.snapshot(),
            diagnostic: errors.fileHandleForReading.readDataToEndOfFile(), reply: reply)
    }
}
private final class C1Fixture {
    let sandbox: URL
    let root: ManagedLibraryRoot
    let input: URL
    let bytes: Data
    let registration: CompleteCopyRegistration
    var executable: URL {
        // Root MUST prebuild this product before these tests. No nested build or
        // toolchain subprocess is ever launched by a test.
        var apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<3 { apple.deleteLastPathComponent() }
        return apple.appendingPathComponent("KoeCLI/.build/debug/KoeCLI")
    }
    init() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("koe-c1-\(UUID())")
        let root = try ManagedLibraryRoot(location: sandbox.appendingPathComponent("library"), libraryID: LibraryID())
        let input = sandbox.appendingPathComponent("complete-synthetic-input.ogg")
        let payload = Array("C1_SYNTHETIC_CONTAINER".utf8)
        var page = [UInt8](repeating: 0, count: 27)
        page.replaceSubrange(0..<4, with: Array("OggS".utf8)); page[5] = 6
        page.replaceSubrange(14..<18, with: [17,34,51,68]); page[26] = 1
        page += [UInt8(payload.count)] + payload
        let crc = DownloadOgg.pageChecksum(page)
        for i in 0..<4 { page[22+i] = UInt8(truncatingIfNeeded: crc >> (i*8)) }
        let bytes = Data(page)
        try DownloadOgg.validate(bytes) // shared strict container validator, not playback
        let copyID = CopyID()
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let registration = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-C1-ALPHA", originalName: "synthetic-entry",
                recordedTime: "20260101000000", byteCount: UInt64(bytes.count)),
            copy: LibraryCopy(id: copyID, relativePath: try ManagedRelativePath("audio/" + copyID.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: UInt64(bytes.count), sha256: digest, evidence: .p1StrictOgg), title: "synthetic-title")
        self.sandbox = sandbox; self.root = root; self.input = input; self.bytes = bytes; self.registration = registration
        do {
            try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data("c1-isolated-fixture-v1".utf8).write(to: sandbox.appendingPathComponent(".koe-store-c1-fixture-v1"))
            try bytes.write(to: input, options: .withoutOverwriting)
        } catch { throw C1HarnessIssue.ioFailure }
    }
    deinit { try? FileManager.default.removeItem(at: sandbox) }
    func start(_ action: String, at root: ManagedLibraryRoot? = nil, request registration: CompleteCopyRegistration? = nil,
               credentialCanary: String? = nil, relativeOverride: String? = nil) throws -> C1Child {
        let registration = registration ?? self.registration
        let request = C1Request(action: action, root: root ?? self.root, registration: registration, completeInput: input,
            recordingID: registration.recordingID, operationID: registration.operationID, rawRelativePath: nil)
        let requestURL = sandbox.appendingPathComponent("\(UUID()).request.json"), responseURL = sandbox.appendingPathComponent("\(UUID()).response.json")
        do {
            var data = try JSONEncoder().encode(request)
            if credentialCanary != nil || relativeOverride != nil {
                var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                if let credentialCanary { json["credential"] = credentialCanary } // synthetic unknown field; no public credential API
                if let relativeOverride, var registration = json["registration"] as? [String: Any], var copy = registration["copy"] as? [String: Any] {
                    copy["relativePath"] = relativeOverride; registration["copy"] = copy; json["registration"] = registration
                }
                data = try JSONSerialization.data(withJSONObject: json)
            }
            try data.write(to: requestURL, options: .withoutOverwriting)
        }
        catch { throw C1HarnessIssue.ioFailure }
        return try C1Child(executable: executable, sandbox: sandbox, request: requestURL, response: responseURL)
    }
    func run(_ action: String, at root: ManagedLibraryRoot? = nil, request: CompleteCopyRegistration? = nil, credentialCanary: String? = nil) throws -> C1Result {
        try start(action, at: root, request: request, credentialCanary: credentialCanary).finish()
    }
}

@Suite struct KoeStoreProcessTests {
    @Test func completeFileRegistrationSurvivesWriterExitAndIndependentReaderProcess() throws {
        let fixture = try C1Fixture()
        let before = try Data(contentsOf: fixture.input)
        let writer = try fixture.run("registerNew")
        let writeConfirmed = writer.code == 0 && writer.reply?.status == "registered"
        #expect(writeConfirmed)
        // Always spawn the independent reader, even when the RED stub refuses
        // the writer. Expectations derive from caller input, not writer output.
        let reader = try fixture.run("query")
        let found = reader.code == 0 && reader.reply?.status == "found"
        #expect(found)
        let same = reader.reply?.record == RegisteredRecording(libraryID: fixture.root.libraryID, registration: fixture.registration)
        #expect(same)
        let sqlite = fixture.root.location.appendingPathComponent("state/library.sqlite")
        let realSQLiteHeader = (try? Data(contentsOf: sqlite).prefix(16)) == Data("SQLite format 3\u{0}".utf8)
        #expect(realSQLiteHeader)
        let untouched = (try? Data(contentsOf: fixture.input)) == before
        #expect(untouched)
    }
    @Test func duplicateOperationInAndAcrossProcessesPreservesAllStableIDs() throws {
        let fixture = try C1Fixture()
        let first = try fixture.run("registerNew") // helper registers this operation twice
        let repeated = try fixture.run("registerExisting")
        let reader = try fixture.run("query")
        let idempotent = first.code == 0 && repeated.code == 0 && reader.code == 0 &&
            first.reply?.record == repeated.reply?.record && reader.reply?.record?.registration == fixture.registration
        #expect(idempotent)
        let oneCandidate = repeated.reply?.candidateCount == 1
        #expect(oneCandidate)
    }
    @Test func candidateMetadataAndDigestDoNotBecomeAPermanentLogicalUniqueKey() throws {
        let fixture = try C1Fixture()
        let first = try fixture.run("registerNew")
        let source = fixture.registration.source, copy = fixture.registration.copy, newCopy = CopyID()
        let distinct = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                recordedTime: source.recordedTime, byteCount: source.byteCount),
            copy: LibraryCopy(id: newCopy, relativePath: try ManagedRelativePath("audio/" + newCopy.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: copy.byteCount, sha256: copy.sha256, evidence: copy.evidence), title: "second-synthetic-logical-record")
        let second = try fixture.run("registerExisting", request: distinct)
        let readFirst = try fixture.run("query"), readSecond = try fixture.run("query", request: distinct)
        let independent = first.code == 0 && second.code == 0 && readFirst.code == 0 && readSecond.code == 0 &&
            readFirst.reply?.record?.registration.recordingID == fixture.registration.recordingID &&
            readSecond.reply?.record?.registration.recordingID == distinct.recordingID && distinct.recordingID != fixture.registration.recordingID
        #expect(independent)
    }
    @Test func missingExistingRootIsRejectedAndNeverCreated() throws {
        let fixture = try C1Fixture()
        let result = try fixture.run("openExisting")
        let refused = result.code != 0 && result.reply?.issue == .rootMissing
        #expect(refused)
        let noFakeRoot = !FileManager.default.fileExists(atPath: fixture.root.location.path)
        #expect(noFakeRoot)
    }
    @Test func wrongLibraryIDCannotOpenOrRecreateExistingRoot() throws {
        let fixture = try C1Fixture()
        let created = try fixture.run("create").code == 0
        #expect(created)
        let wrong = try ManagedLibraryRoot(location: fixture.root.location, libraryID: LibraryID())
        let result = try fixture.run("openExisting", at: wrong)
        let refused = result.code != 0 && result.reply?.issue == .rootIdentityMismatch
        #expect(refused)
        let originalStillOpens = try fixture.run("openExisting").code == 0
        #expect(originalStillOpens)
    }
    @Test func childRejectsEscapingRegistrationPathWithoutChangingAnOutsideSentinel() throws {
        let fixture = try C1Fixture()
        let sentinel = fixture.sandbox.appendingPathComponent("escape.ogg"), bytes = Data("C1_KEEP_OUTSIDE".utf8)
        do { try bytes.write(to: sentinel, options: .withoutOverwriting) } catch { throw C1HarnessIssue.ioFailure }
        let child = try fixture.start("registerExisting", relativeOverride: "../escape.ogg")
        let result = try child.finish()
        let refused = result.code != 0 && result.reply?.issue == .unsafeRelativePath
        #expect(refused)
        let untouched = (try? Data(contentsOf: sentinel)) == bytes
        #expect(untouched)
        let noFakeLibrary = !FileManager.default.fileExists(atPath: fixture.root.location.path)
        #expect(noFakeLibrary)
    }
    @Test(arguments: ["root", "audio"])
    func replacedRootOrAudioLinkIsRejectedWithoutChangingTheOutsideObject(component: String) throws {
        let fixture = try C1Fixture()
        let created = try fixture.run("registerNew").code == 0
        #expect(created)
        let outside = fixture.sandbox.appendingPathComponent("outside")
        let sentinel = outside.appendingPathComponent("keep.txt")
        let sentinelBytes = Data("C1_SYNTHETIC_SENTINEL".utf8)
        do {
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            try sentinelBytes.write(to: sentinel)
            let replaced = component == "root" ? fixture.root.location : fixture.root.location.appendingPathComponent("audio")
            if FileManager.default.fileExists(atPath: replaced.path) { try FileManager.default.moveItem(at: replaced, to: fixture.sandbox.appendingPathComponent("retained-original")) }
            if component == "audio", !FileManager.default.fileExists(atPath: fixture.root.location.path) {
                // Test fixture only, never Store: permits the same negative call
                // to run when the intentional RED backend created nothing.
                try FileManager.default.createDirectory(at: fixture.root.location, withIntermediateDirectories: false)
            }
            try FileManager.default.createSymbolicLink(at: replaced, withDestinationURL: outside)
        } catch { throw C1HarnessIssue.ioFailure }
        let result = try fixture.run("openExisting")
        let rejected = result.code != 0 && result.reply?.issue == .linkedObject
        #expect(rejected)
        let unchanged = (try? Data(contentsOf: sentinel)) == sentinelBytes
        #expect(unchanged)
        let noOutsideDB = !FileManager.default.fileExists(atPath: outside.appendingPathComponent("state/library.sqlite").path)
        #expect(noOutsideDB)
    }
    @Test func twoRealProcessesCompeteAndHolderSIGKILLReleasesTheWriterLock() throws {
        let fixture = try C1Fixture()
        let created = try fixture.run("create").code == 0
        #expect(created)
        let holder = try fixture.start("hold")
        let held = holder.ready()
        #expect(held)
        let competitor = try fixture.run("openExisting")
        let busy = competitor.code != 0 && competitor.reply?.issue == .writerBusy
        #expect(busy)
        let killed = holder.killHolder()
        #expect(killed)
        let terminated = try holder.finish()
        let forced = holder.process.terminationReason == .uncaughtSignal && terminated.code == SIGKILL
        #expect(forced)
        let reopened = try fixture.run("openExisting").code == 0
        #expect(reopened)
    }
    @Test func diagnosticsExcludeUserMetadataCredentialCanaryAndRootPath() throws {
        let fixture = try C1Fixture()
        let canary = "SYNTHETIC-C1-PRIVATE-" + UUID().uuidString
        let source = RecordingSource(id: SourceID(), verifiedSerial: canary, originalName: canary, recordedTime: canary, byteCount: fixture.registration.copy.byteCount)
        let request = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(), source: source,
            copy: fixture.registration.copy, title: canary)
        let privateRoot = try ManagedLibraryRoot(location: fixture.sandbox.appendingPathComponent(canary), libraryID: LibraryID())
        let result = try fixture.run("openExisting", at: privateRoot, request: request, credentialCanary: canary)
        let text = String(decoding: result.diagnostic + result.output, as: UTF8.self)
        let redacted = !text.contains(canary) && !text.contains(fixture.sandbox.path) && !text.contains(fixture.registration.copy.sha256)
        #expect(redacted) // never include the canary or captured text in failure messages
        let diagnostic = try JSONSerialization.jsonObject(with: result.diagnostic) as? [String: Any]
        let whitelist = diagnostic.map { Set($0.keys) == ["version", "phase", "issue"] } ?? false
        #expect(whitelist)
    }
}
#endif
