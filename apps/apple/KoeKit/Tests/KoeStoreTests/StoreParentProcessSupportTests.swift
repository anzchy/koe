#if os(macOS)
import Foundation
import Darwin
import Testing
@testable import KoeStore

private struct ParentRequest: Encodable {
    let action: String
    let root: ManagedLibraryRoot
    let recordingID: RecordingID
    let operationID: OperationID
}
private struct ParentReply: Decodable {
    let status: String
    let issue: StoreIssue?
    let record: RegisteredRecording?
}
private struct ParentPrepared: Sendable { let launch: StoreParentLaunch; let response: URL }
private func parentPrepare(_ fixture: C1Fixture, action: String = "query", root: ManagedLibraryRoot? = nil) throws -> ParentPrepared {
    let request = fixture.sandbox.appendingPathComponent(UUID().uuidString + ".parent-request.json")
    let response = fixture.sandbox.appendingPathComponent(UUID().uuidString + ".parent-response.json")
    let payload = ParentRequest(action: action, root: root ?? fixture.root,
        recordingID: fixture.registration.recordingID, operationID: fixture.registration.operationID)
    try JSONEncoder().encode(payload).write(to: request, options: .withoutOverwriting)
    var launch = StoreParentLaunch(executable: fixture.executable,
        arguments: ["--store-test-v1", fixture.sandbox.path, request.path, response.path], sandbox: fixture.sandbox, seconds: 5)
    launch.holdInput = action == "hold"
    return .init(launch: launch, response: response)
}
private func parentSeed(_ fixture: C1Fixture) async throws {
    let library = try await KoeLibrary.open(.createNew(fixture.root))
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
    await library.close()
}
private func parentBystander(_ fixture: C1Fixture) throws -> C3ChildLaunch {
    let p = try parentPrepare(fixture, action: "hold")
    return .init(executable: fixture.executable, sandbox: fixture.sandbox,
        request: fixture.sandbox.appendingPathComponent(UUID().uuidString + ".bystander-request.json"), response: p.response,
        requestData: try JSONEncoder().encode(ParentRequest(action: "hold", root: fixture.root,
            recordingID: fixture.registration.recordingID, operationID: fixture.registration.operationID)), holdInput: true)
}
@Suite(.storeExecutor) struct StoreParentProcessSupportTests {
    @Test func realCLIQueryRetainsIdentityTitleAndBytes() async throws {
        let fixture = try C1Fixture(); defer { withExtendedLifetime(fixture) {} }
        try await parentSeed(fixture)
        let p = try parentPrepare(fixture)
        let value = try await StoreParentProcessSupport.run(p.launch)
        let reply = try JSONDecoder().decode(ParentReply.self, from: Data(contentsOf: p.response))
        #expect(value.reason == .exit && value.status == 0 && !value.workerWasMainThread)
        #expect(reply.status == "found" && reply.issue == nil)
        #expect(reply.record == RegisteredRecording(libraryID: fixture.root.libraryID, registration: fixture.registration))
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }
    @Test func realCLIRefusalIsAnExitNotAWatchdogPass() async throws {
        let fixture = try C1Fixture(); defer { withExtendedLifetime(fixture) {} }
        try await parentSeed(fixture)
        let wrong = try ManagedLibraryRoot(location: fixture.root.location, libraryID: LibraryID())
        let p = try parentPrepare(fixture, root: wrong)
        let value = try await StoreParentProcessSupport.run(p.launch)
        let reply = try JSONDecoder().decode(ParentReply.self, from: Data(contentsOf: p.response))
        #expect(value.reason == .exit && value.status == 1)
        #expect(reply.status == "rejected" && reply.issue == .rootIdentityMismatch && reply.record == nil)
    }
    @Test func ownFiveSecondDeadlineReapsOnlyOwnReadyChild() async throws {
        let own = try C1Fixture(), other = try C1Fixture(), bystander = C3HeldCLI()
        defer { withExtendedLifetime((own, other)) {} }
        try await parentSeed(own); try await parentSeed(other)
        try await bystander.start(parentBystander(other))
        do {
            var detected = false
            do { _ = try await StoreParentProcessSupport.run(parentPrepare(own, action: "hold").launch) }
            catch StoreParentIssue.deadline(let ready, let status, let reason) {
                detected = ready && status == SIGKILL && reason == .uncaughtSignal
            }
            #expect(detected)
            #expect(await bystander.alive())
            #expect(try await bystander.finish() == .exited(0))
            #expect(try Data(contentsOf: own.root.location.appendingPathComponent(own.registration.copy.relativePath.value)) == own.bytes)
            #expect(try Data(contentsOf: other.root.location.appendingPathComponent(other.registration.copy.relativePath.value)) == other.bytes)
        } catch { _ = try? await bystander.stop(); throw error }
    }
    @Test func cancellationStillJoinsAndLateDuplicateReleaseIsHarmless() async throws {
        let fixture = try C1Fixture(); defer { withExtendedLifetime(fixture) {} }
        try await parentSeed(fixture)
        let prepared = try parentPrepare(fixture, action: "hold")
        let ready = AsyncStream<C3ChildInput>.makeStream()
        var configured = prepared.launch
        configured.releaseOnReady = { ready.continuation.yield($0) }
        let launch = configured
        let task = Task {
            defer { ready.continuation.finish() }
            return try await StoreParentProcessSupport.run(launch)
        }
        do {
            var events = ready.stream.makeAsyncIterator()
            let input = try #require(await events.next())
            task.cancel()
            try input.release()
            let result = try await task.value
            try input.release() // after termination: already closed, never a new child
            #expect(result.reason == .exit && result.status == 0)
            let reply = try JSONDecoder().decode(ParentReply.self, from: Data(contentsOf: prepared.response))
            #expect(reply.status == "closed")
            let library = try await KoeLibrary.open(.openExisting(fixture.root))
            #expect(try await library.recording(fixture.registration.recordingID)?.registration == fixture.registration)
            await library.close()
        } catch { _ = await task.result; throw error }
    }
    @Test func realSQLiteHealthyAndRejectedStatementsKeepDatabaseBytes() async throws {
        let fixture = try C1Fixture(); defer { withExtendedLifetime(fixture) {} }
        try await parentSeed(fixture)
        let database = LibraryLayout(root: fixture.root).databaseLocation
        let before = try Data(contentsOf: database)
        let healthy = StoreParentLaunch(executable: URL(fileURLWithPath: "/usr/bin/sqlite3"),
            arguments: ["-batch", "-noheader", database.path, "SELECT count(*) FROM logical_recordings;"], sandbox: fixture.sandbox, seconds: 5)
        let rejected = StoreParentLaunch(executable: healthy.executable,
            arguments: ["-batch", "-noheader", database.path, "SELECT * FROM synthetic_table_that_does_not_exist;"], sandbox: fixture.sandbox, seconds: 5)
        let first = try await StoreParentProcessSupport.run(healthy), second = try await StoreParentProcessSupport.run(rejected)
        #expect(first.status == 0 && first.stdout == Data("1\n".utf8))
        #expect(second.reason == .exit && second.status != 0 && !second.stderr.isEmpty)
        #expect(try Data(contentsOf: database) == before)
    }
}
#endif
