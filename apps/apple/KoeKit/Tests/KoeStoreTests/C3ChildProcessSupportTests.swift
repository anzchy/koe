#if os(macOS)
import Foundation
import Darwin
import Testing
@testable import KoeStore

private struct C3SupportRequest: Encodable {
    let action: String
    let root: ManagedLibraryRoot
    let recordingID: RecordingID?
    let operationID: OperationID?
}
private struct C3SupportReply: Decodable {
    let status: String
    let issue: StoreIssue?
    let record: RegisteredRecording?
}
private func c3SupportLaunch(_ fixture: C1Fixture, action: String = "query", root: ManagedLibraryRoot? = nil) throws -> C3ChildLaunch {
    let request = C3SupportRequest(action: action, root: root ?? fixture.root,
        recordingID: fixture.registration.recordingID, operationID: fixture.registration.operationID)
    return C3ChildLaunch(executable: fixture.executable, sandbox: fixture.sandbox,
        request: fixture.sandbox.appendingPathComponent(UUID().uuidString + ".support-request.json"),
        response: fixture.sandbox.appendingPathComponent(UUID().uuidString + ".support-reply.json"),
        requestData: try JSONEncoder().encode(request), holdInput: action == "hold")
}
private func c3SupportSeed(_ fixture: C1Fixture) async throws {
    let library = try await KoeLibrary.open(.createNew(fixture.root))
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration); await library.close()
}
@Suite(.storeExecutor) struct C3ChildProcessSupportTests {
    @Test func realIndependentQueryPreservesRecordedFacts() async throws {
        let fixture = try C1Fixture(); defer { withExtendedLifetime(fixture) {} }
        try await c3SupportSeed(fixture)
        let launch = try c3SupportLaunch(fixture)
        let value = try await StoreTestBlocking.run { try C3ChildProcessSupport.runBlocking(launch) }
        let reply = try JSONDecoder().decode(C3SupportReply.self, from: value.response)
        #expect(value.ending == .exited(0) && reply.status == "found" && reply.issue == nil)
        #expect(reply.record == RegisteredRecording(libraryID: fixture.root.libraryID, registration: fixture.registration))
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }
    @Test func controlledCLIRefusalRemainsARealNormalExit() async throws {
        let fixture = try C1Fixture(); defer { withExtendedLifetime(fixture) {} }
        try await c3SupportSeed(fixture)
        let wrong = try ManagedLibraryRoot(location: fixture.root.location, libraryID: LibraryID())
        let launch = try c3SupportLaunch(fixture, root: wrong)
        let value = try await StoreTestBlocking.run { try C3ChildProcessSupport.runBlocking(launch) }
        let reply = try JSONDecoder().decode(C3SupportReply.self, from: value.response)
        #expect(value.ending == .exited(1) && reply.status == "rejected" && reply.issue == .rootIdentityMismatch)
        #expect(reply.record == nil)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }
    @Test func ownReadyHoldTimesOutAndReapsWithoutKillingOtherHold() async throws {
        let own = try C1Fixture(), unrelated = try C1Fixture(), holder = C3HeldCLI()
        defer { withExtendedLifetime((own, unrelated)) {} }
        try await c3SupportSeed(own); try await c3SupportSeed(unrelated)
        try await holder.start(c3SupportLaunch(unrelated, action: "hold"))
        do {
            let launch = try c3SupportLaunch(own, action: "hold")
            var deadlineObserved = false
            do { _ = try await StoreTestBlocking.run { try C3ChildProcessSupport.runBlocking(launch) } }
            catch C3ChildProcessIssue.deadline(let ready, let ending) {
                #expect(ready && ending == .signalled(SIGKILL))
                deadlineObserved = ready && ending == .signalled(SIGKILL)
            }
            #expect(deadlineObserved)
            #expect(await holder.alive())
            #expect(try await holder.finish() == .exited(0))
            #expect(try Data(contentsOf: own.root.location.appendingPathComponent(own.registration.copy.relativePath.value)) == own.bytes)
            #expect(try Data(contentsOf: unrelated.root.location.appendingPathComponent(unrelated.registration.copy.relativePath.value)) == unrelated.bytes)
        } catch { _ = try? await holder.stop(); throw error }
    }
}
#endif
