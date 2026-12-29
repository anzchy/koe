#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing
import KoeStore
import KoeDownload

private enum C2ProcessSetupIssue: Error { case helperNotBuilt, processDeadline }
private struct C2ReaderRequest: Encodable {
    let action = "query"
    let root: ManagedLibraryRoot
    let registration: CompleteCopyRegistration
    let recordingID: RecordingID
    let operationID: OperationID
}
private struct C2ReaderReply: Decodable {
    let status: String
    let issue: StoreIssue?
    let record: RegisteredRecording?
}
private struct C2ReaderResult {
    let exit: Int32
    let reply: C2ReaderReply?
    let output: Data
    let diagnostic: Data
}
// Uses the existing prebuilt, real C1 public library helper, not a shell fake or
// nested compiler. A missing helper is a setup failure, NEVER a behavioral RED.
private func c2ReadInNewProcess(_ fixture: C1Fixture) throws -> C2ReaderResult {
    guard FileManager.default.isExecutableFile(atPath: fixture.executable.path) else { throw C2ProcessSetupIssue.helperNotBuilt }
    let input = fixture.sandbox.appendingPathComponent(UUID().uuidString + ".query.json")
    let response = fixture.sandbox.appendingPathComponent(UUID().uuidString + ".reply.json")
    let registration = fixture.registration
    try JSONEncoder().encode(C2ReaderRequest(root: fixture.root, registration: registration,
        recordingID: registration.recordingID, operationID: registration.operationID)).write(to: input, options: .withoutOverwriting)
    let child = Process(), output = Pipe(), errors = Pipe(), done = DispatchSemaphore(value: 0)
    child.executableURL = fixture.executable
    child.arguments = ["--store-test-v1", fixture.sandbox.path, input.path, response.path]
    child.standardOutput = output; child.standardError = errors
    child.terminationHandler = { _ in done.signal() }
    try child.run()
    try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
    guard done.wait(timeout: .now() + 5) == .success else {
        if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
        throw C2ProcessSetupIssue.processDeadline
    }
    let reply = try? JSONDecoder().decode(C2ReaderReply.self, from: Data(contentsOf: response))
    return C2ReaderResult(exit: child.terminationStatus, reply: reply,
        output: output.fileHandleForReading.readDataToEndOfFile(), diagnostic: errors.fileHandleForReading.readDataToEndOfFile())
}

@Suite struct DownloadRegistrationProcessTests {
    @Test func publishedReceiptReconcilesTwiceAndIndependentProcessFindsOneOperation() async throws {
        let fixture = try C1Fixture()
        // The writer/helper must be built before the test, even when the C2
        // storage scaffold stops at implementationPending before it is launched.
        guard FileManager.default.isExecutableFile(atPath: fixture.executable.path) else { throw C2ProcessSetupIssue.helperNotBuilt }
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        let intentIssue = await c2Issue { try await handoff.persistIntent(intent) }
        #expect(intentIssue == nil)
        guard intentIssue == nil else { await library.close(); return }
        let draft = try c2Receipt(fixture, intent: intent)
        let part = fixture.root.location.appendingPathComponent(draft.part.value)
        let file = FileManager.default
        try fixture.bytes.write(to: part, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: part); try handle.synchronize(); try handle.close()
        var object = stat()
        guard lstat(part.path, &object) == 0 else { await library.close(); throw StoreIssue.storageUnavailable }
        let receipt = try c2Receipt(fixture, intent: intent,
            object: .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)))
        let receiptIssue = await c2Issue { try await handoff.persistValidatedReceipt(receipt) }
        #expect(receiptIssue == nil)
        guard receiptIssue == nil else { await library.close(); return }
        // An explicit isolated filesystem crash-state fixture: link succeeded,
        // unlink did not. It is NOT a claimed end-to-end queue crash injection.
        let destination = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        try file.linkItem(at: part, to: destination)
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        let recovery = DownloadRegistrationHandoff(library: reopened)
        do {
            let first = try await recovery.reconcile(), second = try await recovery.reconcile()
            #expect(first.filter { $0.operationID == intent.operationID }.count == 1)
            #expect(second.filter { $0.operationID == intent.operationID }.count == 1)
            #expect(first.first { $0.operationID == intent.operationID }?.state == .registered)
            #expect(first.first { $0.operationID == intent.operationID }?.recovered == true)
            #expect(try await reopened.candidates(matching: fixture.registration.source).count == 1)
        } catch { Issue.record("published receipt reconciliation unavailable") }
        await reopened.close()
        let reader = try c2ReadInNewProcess(fixture)
        #expect(reader.exit == 0 && reader.reply?.status == "found")
        #expect(reader.reply?.record == RegisteredRecording(libraryID: fixture.root.libraryID, registration: fixture.registration))
        #expect(reader.output.isEmpty && reader.diagnostic.isEmpty)
        #expect(try Data(contentsOf: destination) == fixture.bytes)
        // No C6 cleanup is tested or authorized by this phase.
        #expect(try Data(contentsOf: part) == fixture.bytes)
    }

    @Test func preexistingCompleteFileWithoutReceiptIsNotGuessedIntoTheRealDatabase() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let path = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try fixture.bytes.write(to: path, options: .withoutOverwriting)
        #expect(try await library.recording(fixture.registration.recordingID) == nil)
        await library.close()
        let reader = try c2ReadInNewProcess(fixture)
        #expect(reader.exit != 0 && reader.reply?.issue == .notFound)
        #expect(reader.output.isEmpty)
        let diagnostic = try JSONDecoder().decode(StoreDiagnostic.self, from: reader.diagnostic)
        #expect(diagnostic.phase == .query && diagnostic.issue == .notFound)
        #expect(try Data(contentsOf: path) == fixture.bytes)
    }
}
#endif
