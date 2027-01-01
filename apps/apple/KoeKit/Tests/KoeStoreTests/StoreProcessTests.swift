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
private struct C1Launch: Sendable {
    let executable: URL, sandbox: URL, request: URL, response: URL
    func start() throws -> C1Child { try C1Child(executable: executable, sandbox: sandbox, request: request, response: response) }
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
// One child that must stay alive between steps. The actor's own queue owns it
// and does its waiting, so no thread of the cooperative pool is held.
private actor C1Holder {
    private nonisolated let queue = DispatchSerialQueue(label: "koe.store-tests.holder")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let launch: C1Launch
    private var child: C1Child?
    init(_ launch: C1Launch) { self.launch = launch }
    func startAndWaitUntilReady() throws -> Bool {
        let child = try launch.start()
        self.child = child
        return child.ready()
    }
    func killHolder() -> Bool { child?.killHolder() ?? false }
    func finish() throws -> (result: C1Result, reason: Process.TerminationReason) {
        guard let child else { throw C1HarnessIssue.ioFailure }
        return (try child.finish(), child.process.terminationReason)
    }
}
final class C1Fixture {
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
    private func prepare(_ action: String, at root: ManagedLibraryRoot? = nil, request registration: CompleteCopyRegistration? = nil,
               credentialCanary: String? = nil, relativeOverride: String? = nil) throws -> C1Launch {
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
        return C1Launch(executable: executable, sandbox: sandbox, request: requestURL, response: responseURL)
    }
    fileprivate func run(_ action: String, at root: ManagedLibraryRoot? = nil, request: CompleteCopyRegistration? = nil, credentialCanary: String? = nil,
                         relativeOverride: String? = nil) async throws -> C1Result {
        let launch = try prepare(action, at: root, request: request, credentialCanary: credentialCanary, relativeOverride: relativeOverride)
        return try await StoreTestBlocking.run { try launch.start().finish() }
    }
    fileprivate func holder() throws -> C1Holder { C1Holder(try prepare("hold")) }
}

@Suite(.storeExecutor) struct KoeStoreProcessTests {
    @Test func completeFileRegistrationSurvivesWriterExitAndIndependentReaderProcess() async throws {
        let fixture = try C1Fixture()
        let before = try Data(contentsOf: fixture.input)
        let writer = try await fixture.run("registerNew")
        let writeConfirmed = writer.code == 0 && writer.reply?.status == "registered"
        #expect(writeConfirmed)
        // Always spawn the independent reader, even when the RED stub refuses
        // the writer. Expectations derive from caller input, not writer output.
        let reader = try await fixture.run("query")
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
    @Test func duplicateOperationInAndAcrossProcessesPreservesAllStableIDs() async throws {
        let fixture = try C1Fixture()
        let first = try await fixture.run("registerNew") // helper registers this operation twice
        let repeated = try await fixture.run("registerExisting")
        let reader = try await fixture.run("query")
        let idempotent = first.code == 0 && repeated.code == 0 && reader.code == 0 &&
            first.reply?.record == repeated.reply?.record && reader.reply?.record?.registration == fixture.registration
        #expect(idempotent)
        let oneCandidate = repeated.reply?.candidateCount == 1
        #expect(oneCandidate)
    }
    @Test func candidateMetadataAndDigestDoNotBecomeAPermanentLogicalUniqueKey() async throws {
        let fixture = try C1Fixture()
        let first = try await fixture.run("registerNew")
        let source = fixture.registration.source, copy = fixture.registration.copy, newCopy = CopyID()
        let distinct = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                recordedTime: source.recordedTime, byteCount: source.byteCount),
            copy: LibraryCopy(id: newCopy, relativePath: try ManagedRelativePath("audio/" + newCopy.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: copy.byteCount, sha256: copy.sha256, evidence: copy.evidence), title: "second-synthetic-logical-record")
        let second = try await fixture.run("registerExisting", request: distinct)
        let readFirst = try await fixture.run("query"), readSecond = try await fixture.run("query", request: distinct)
        let independent = first.code == 0 && second.code == 0 && readFirst.code == 0 && readSecond.code == 0 &&
            readFirst.reply?.record?.registration.recordingID == fixture.registration.recordingID &&
            readSecond.reply?.record?.registration.recordingID == distinct.recordingID && distinct.recordingID != fixture.registration.recordingID
        #expect(independent)
    }
    @Test func missingExistingRootIsRejectedAndNeverCreated() async throws {
        let fixture = try C1Fixture()
        let result = try await fixture.run("openExisting")
        let refused = result.code != 0 && result.reply?.issue == .rootMissing
        #expect(refused)
        let noFakeRoot = !FileManager.default.fileExists(atPath: fixture.root.location.path)
        #expect(noFakeRoot)
    }
    @Test func wrongLibraryIDCannotOpenOrRecreateExistingRoot() async throws {
        let fixture = try C1Fixture()
        let created = try await fixture.run("create").code == 0
        #expect(created)
        let wrong = try ManagedLibraryRoot(location: fixture.root.location, libraryID: LibraryID())
        let result = try await fixture.run("openExisting", at: wrong)
        let refused = result.code != 0 && result.reply?.issue == .rootIdentityMismatch
        #expect(refused)
        let originalStillOpens = try await fixture.run("openExisting").code == 0
        #expect(originalStillOpens)
    }
    @Test func childRejectsEscapingRegistrationPathWithoutChangingAnOutsideSentinel() async throws {
        let fixture = try C1Fixture()
        let sentinel = fixture.sandbox.appendingPathComponent("escape.ogg"), bytes = Data("C1_KEEP_OUTSIDE".utf8)
        do { try bytes.write(to: sentinel, options: .withoutOverwriting) } catch { throw C1HarnessIssue.ioFailure }
        let result = try await fixture.run("registerExisting", relativeOverride: "../escape.ogg")
        let refused = result.code != 0 && result.reply?.issue == .unsafeRelativePath
        #expect(refused)
        let untouched = (try? Data(contentsOf: sentinel)) == bytes
        #expect(untouched)
        let noFakeLibrary = !FileManager.default.fileExists(atPath: fixture.root.location.path)
        #expect(noFakeLibrary)
    }
    @Test(arguments: ["root", "audio"])
    func replacedRootOrAudioLinkIsRejectedWithoutChangingTheOutsideObject(component: String) async throws {
        let fixture = try C1Fixture()
        let created = try await fixture.run("registerNew").code == 0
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
        let result = try await fixture.run("openExisting")
        let rejected = result.code != 0 && result.reply?.issue == .linkedObject
        #expect(rejected)
        let unchanged = (try? Data(contentsOf: sentinel)) == sentinelBytes
        #expect(unchanged)
        let noOutsideDB = !FileManager.default.fileExists(atPath: outside.appendingPathComponent("state/library.sqlite").path)
        #expect(noOutsideDB)
    }
    @Test func twoRealProcessesCompeteAndHolderSIGKILLReleasesTheWriterLock() async throws {
        let fixture = try C1Fixture()
        let created = try await fixture.run("create").code == 0
        #expect(created)
        let holder = try fixture.holder()
        let held = try await holder.startAndWaitUntilReady()
        #expect(held)
        let competitor = try await fixture.run("openExisting")
        let busy = competitor.code != 0 && competitor.reply?.issue == .writerBusy
        #expect(busy)
        let killed = await holder.killHolder()
        #expect(killed)
        let (terminated, reason) = try await holder.finish()
        let forced = reason == .uncaughtSignal && terminated.code == SIGKILL
        #expect(forced)
        let reopened = try await fixture.run("openExisting").code == 0
        #expect(reopened)
    }
    @Test func diagnosticsExcludeUserMetadataCredentialCanaryAndRootPath() async throws {
        let fixture = try C1Fixture()
        let canary = "SYNTHETIC-C1-PRIVATE-" + UUID().uuidString
        let source = RecordingSource(id: SourceID(), verifiedSerial: canary, originalName: canary, recordedTime: canary, byteCount: fixture.registration.copy.byteCount)
        let request = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(), source: source,
            copy: fixture.registration.copy, title: canary)
        let privateRoot = try ManagedLibraryRoot(location: fixture.sandbox.appendingPathComponent(canary), libraryID: LibraryID())
        let result = try await fixture.run("openExisting", at: privateRoot, request: request, credentialCanary: canary)
        let text = String(decoding: result.diagnostic + result.output, as: UTF8.self)
        let redacted = !text.contains(canary) && !text.contains(fixture.sandbox.path) && !text.contains(fixture.registration.copy.sha256)
        #expect(redacted) // never include the canary or captured text in failure messages
        let diagnostic = try JSONSerialization.jsonObject(with: result.diagnostic) as? [String: Any]
        let whitelist = diagnostic.map { Set($0.keys) == ["version", "phase", "issue"] } ?? false
        #expect(whitelist)
    }
}
#endif

#if os(macOS)
extension KoeStoreProcessTests {
    @Test(arguments: ["digest", "length", "ogg", "symlink"])
    func actualManagedFileMustMatchItsCompleteEvidenceBeforeRegistration(fault: String) async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            var bytes = fixture.bytes
            var source = fixture.registration.source
            var size = fixture.registration.copy.byteCount
            var digest = fixture.registration.copy.sha256
            let destination = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
            if fault == "ogg" {
                bytes[22] ^= 1 // keep size/digest coherent, invalidate the actual Ogg checksum
                digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            if fault == "digest" { digest = String(repeating: "0", count: 64) }
            if fault == "length" {
                size += 1
                source = RecordingSource(id: source.id, verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                    recordedTime: source.recordedTime, byteCount: size)
            }
            let outside = fixture.sandbox.appendingPathComponent("complete-outside.ogg")
            if fault == "symlink" {
                try bytes.write(to: outside, options: .withoutOverwriting)
                try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: outside)
            } else { try bytes.write(to: destination, options: .withoutOverwriting) }
            let copy = LibraryCopy(id: fixture.registration.copy.id, relativePath: fixture.registration.copy.relativePath,
                byteCount: size, sha256: digest, evidence: .p1StrictOgg)
            let request = CompleteCopyRegistration(operationID: fixture.registration.operationID, attemptID: fixture.registration.attemptID,
                recordingID: fixture.registration.recordingID, source: source, copy: copy, title: fixture.registration.title)
            let expected: StoreIssue = fault == "symlink" ? .linkedObject : .invalidCompleteFile
            await #expect(throws: expected) { try await library.registerCompleteCopy(request) }
            let notRegistered = try await library.recording(request.recordingID) == nil
            #expect(notRegistered)
            let noOperation = try await library.registration(for: request.operationID) == nil
            let noCandidate = try await library.candidates(matching: request.source).isEmpty
            #expect(noOperation && noCandidate)
            let fileKept = (try? Data(contentsOf: fault == "symlink" ? outside : destination)) == bytes
            #expect(fileKept)
            if fault == "symlink" {
                let intact = (try? Data(contentsOf: outside)) == fixture.bytes
                #expect(intact)
            }
            await library.close()
            let freshReader = try await fixture.run("query")
            let absentAfterReopen = freshReader.code != 0 && freshReader.reply?.issue == .notFound
            #expect(absentAfterReopen)
        } catch { await library.close(); throw error }
    }

    @Test func conflictingOperationCannotReplaceCommittedIDsAndCloseReleasesTheLease() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
            let original = try await library.registerCompleteCopy(fixture.registration)
            let otherID = RecordingID(), otherCopyID = CopyID(), source = fixture.registration.source
            let otherCopy = LibraryCopy(id: otherCopyID, relativePath: try ManagedRelativePath("audio/" + otherCopyID.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: fixture.registration.copy.byteCount, sha256: fixture.registration.copy.sha256, evidence: .p1StrictOgg)
            let otherFile = fixture.root.location.appendingPathComponent(otherCopy.relativePath.value)
            try fixture.bytes.write(to: otherFile, options: .withoutOverwriting)
            let conflict = CompleteCopyRegistration(operationID: fixture.registration.operationID, attemptID: AttemptID(), recordingID: otherID,
                source: RecordingSource(id: SourceID(), verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                    recordedTime: source.recordedTime, byteCount: source.byteCount), copy: otherCopy, title: "conflicting-synthetic-title")
            await #expect(throws: StoreIssue.operationConflict) { try await library.registerCompleteCopy(conflict) }
            let preserved = try await library.recording(fixture.registration.recordingID) == original
            let noOther = try await library.recording(otherID) == nil
            #expect(preserved && noOther)
            let operationPreserved = try await library.registration(for: fixture.registration.operationID) == original
            let bothFilesKept = (try? Data(contentsOf: otherFile)) == fixture.bytes &&
                (try? Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value))) == fixture.bytes
            #expect(operationPreserved && bothFilesKept)
            await library.close(); await library.close()
            await #expect(throws: StoreIssue.closed) { try await library.recording(fixture.registration.recordingID) }
            let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
            do {
                let durable = try await reopened.registration(for: fixture.registration.operationID) == original
                #expect(durable)
                let stillNoOther = try await reopened.recording(otherID) == nil
                #expect(stillNoOther)
                await reopened.close()
            } catch { await reopened.close(); throw error }
            let freshA = try await fixture.run("query"), freshB = try await fixture.run("query", request: conflict)
            let durableAcrossProcesses = freshA.code == 0 && freshA.reply?.record == original &&
                freshB.code != 0 && freshB.reply?.issue == .notFound
            #expect(durableAcrossProcesses)
        } catch { await library.close(); throw error }
    }
}
#endif

#if os(macOS)
extension KoeStoreProcessTests {
    @Test func managedRootPreflightRejectsAudioReplacementWhileLibraryIsOpen() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            let layout = try await library.validateManagedRoot()
            let bound = layout.root == fixture.root && layout.audioDirectory.lastPathComponent == "audio"
            #expect(bound)
            let outside = fixture.sandbox.appendingPathComponent("preflight-outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            try FileManager.default.moveItem(at: layout.audioDirectory, to: fixture.sandbox.appendingPathComponent("retained-audio"))
            try FileManager.default.createSymbolicLink(at: layout.audioDirectory, withDestinationURL: outside)
            await #expect(throws: StoreIssue.linkedObject) { try await library.validateManagedRoot() }
            let unchanged = (try? FileManager.default.contentsOfDirectory(atPath: outside.path))?.isEmpty == true
            #expect(unchanged)
            await library.close()
        } catch { await library.close(); throw error }
    }
}
#endif

#if os(macOS)
extension KoeStoreProcessTests {
    @Test func aValidDifferentContentCannotSilentlyReuseAnExistingLogicalID() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
            let original = try await library.registerCompleteCopy(fixture.registration)
            var different = fixture.bytes
            different[different.count - 1] ^= 1
            for index in 22..<26 { different[index] = 0 }
            let crc = DownloadOgg.pageChecksum(Array(different))
            for i in 0..<4 { different[22+i] = UInt8(truncatingIfNeeded: crc >> (i*8)) }
            try DownloadOgg.validate(different) // a valid complete container, not a corrupt-file rejection
            let copyID = CopyID(), source = fixture.registration.source
            let copy = LibraryCopy(id: copyID, relativePath: try ManagedRelativePath("audio/" + copyID.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: UInt64(different.count), sha256: SHA256.hash(data: different).map { String(format: "%02x", $0) }.joined(), evidence: .p1StrictOgg)
            let request = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: fixture.registration.recordingID,
                source: RecordingSource(id: SourceID(), verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                    recordedTime: source.recordedTime, byteCount: source.byteCount), copy: copy)
            let newFile = fixture.root.location.appendingPathComponent(copy.relativePath.value)
            try different.write(to: newFile, options: .withoutOverwriting)
            await #expect(throws: StoreIssue.operationConflict) { try await library.registerCompleteCopy(request) }
            let preserved = try await library.recording(fixture.registration.recordingID) == original
            let completeFileKept = (try? Data(contentsOf: newFile)) == different
            #expect(preserved && completeFileKept)
            await library.close()
        } catch { await library.close(); throw error }
    }
}
#endif

#if os(macOS)
extension KoeStoreProcessTests {
    @Test func registrationRejectsOpenedAudioReplacementAndPreservesOutsideFileAndOldRecord() async throws {
        let fixture = try C1Fixture()
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        do {
            let audio = LibraryLayout(root: fixture.root).audioDirectory
            try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
            let original = try await library.registerCompleteCopy(fixture.registration)
            let copyID = CopyID(), source = fixture.registration.source
            let copy = LibraryCopy(id: copyID, relativePath: try ManagedRelativePath("audio/" + copyID.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: fixture.registration.copy.byteCount, sha256: fixture.registration.copy.sha256, evidence: .p1StrictOgg)
            let request = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
                source: RecordingSource(id: SourceID(), verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                    recordedTime: source.recordedTime, byteCount: source.byteCount), copy: copy)
            let outside = fixture.sandbox.appendingPathComponent("registration-outside"), retained = fixture.sandbox.appendingPathComponent("registration-retained-audio")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            let sentinel = outside.appendingPathComponent(copyID.rawValue.uuidString.lowercased() + ".ogg")
            try fixture.bytes.write(to: sentinel, options: .withoutOverwriting) // valid bytes: only ownership should reject
            try FileManager.default.moveItem(at: audio, to: retained)
            try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: outside)
            await #expect(throws: StoreIssue.linkedObject) { try await library.registerCompleteCopy(request) }
            let sentinelKept = (try? Data(contentsOf: sentinel)) == fixture.bytes
            #expect(sentinelKept)
            try FileManager.default.removeItem(at: audio) // this newly created synthetic symlink only
            try FileManager.default.moveItem(at: retained, to: audio)
            let oldPreserved = try await library.recording(fixture.registration.recordingID) == original
            let newAbsent = try await library.recording(request.recordingID) == nil
            let operationAbsent = try await library.registration(for: request.operationID) == nil
            #expect(oldPreserved && newAbsent && operationAbsent)
            await library.close()
        } catch { await library.close(); throw error }
    }

    @Test func successfulRegistrationQueryAndConflictKeepDiagnosticsFreeOfStoredMetadata() async throws {
        let fixture = try C1Fixture()
        let canary = "SYNTHETIC-C1-PRIVATE-" + UUID().uuidString
        let root = try ManagedLibraryRoot(location: fixture.sandbox.appendingPathComponent(canary + "-ROOT"), libraryID: fixture.root.libraryID)
        let source = RecordingSource(id: SourceID(), verifiedSerial: canary + "-SERIAL", originalName: canary + "-NAME",
            recordedTime: fixture.registration.source.recordedTime, byteCount: fixture.registration.copy.byteCount)
        let request = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: source, copy: fixture.registration.copy, title: canary + "-TITLE")
        let writer = try await fixture.run("registerNew", at: root, request: request, credentialCanary: canary)
        let reader = try await fixture.run("query", at: root, request: request)
        let expected = RegisteredRecording(libraryID: root.libraryID, registration: request)
        let storedAndReturned = writer.code == 0 && reader.code == 0 && writer.reply?.record == expected && reader.reply?.record == expected
        #expect(storedAndReturned) // explicit domain/fixture response may contain metadata
        let conflictingCopyID = CopyID()
        let conflictingCopy = LibraryCopy(id: conflictingCopyID, relativePath: try ManagedRelativePath("audio/" + conflictingCopyID.rawValue.uuidString.lowercased() + ".ogg"),
            byteCount: request.copy.byteCount, sha256: request.copy.sha256, evidence: .p1StrictOgg)
        let conflicting = CompleteCopyRegistration(operationID: request.operationID, attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: source.verifiedSerial, originalName: source.originalName,
                recordedTime: source.recordedTime, byteCount: source.byteCount), copy: conflictingCopy, title: canary + "-CONFLICT")
        let rejected = try await fixture.run("registerExisting", at: root, request: conflicting, credentialCanary: canary)
        let conflictRejected = rejected.code != 0 && rejected.reply?.issue == .operationConflict
        #expect(conflictRejected)
        let successfulOutputIsWhitelisted = writer.output.isEmpty && writer.diagnostic.isEmpty && reader.output.isEmpty && reader.diagnostic.isEmpty && rejected.output.isEmpty
        #expect(successfulOutputIsWhitelisted)
        let text = String(decoding: writer.output + writer.diagnostic + reader.output + reader.diagnostic + rejected.output + rejected.diagnostic, as: UTF8.self)
        let metadataHidden = !text.contains(canary) && !text.contains(root.location.path) && !text.contains(fixture.sandbox.path) && !text.contains(request.copy.sha256)
        #expect(metadataHidden)
        let diagnostic = try JSONSerialization.jsonObject(with: rejected.diagnostic) as? [String: Any]
        let closedDiagnostic = diagnostic.map { Set($0.keys) == ["version", "phase", "issue"] &&
            $0["phase"] as? String == "registration" && $0["issue"] as? String == "operationConflict" } ?? false
        #expect(closedDiagnostic)
    }
}
#endif
