#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing

private struct ProducerCrashSetupFailure: Error {}
private struct CrashProducerIdentity: Decodable { let operationID: UUID? }
private struct CrashRecovery: Decodable, Sendable {
    struct Operation: Decodable, Equatable, Sendable { let operationID: UUID; let attemptID: UUID; let state: String; let recordingID: UUID?; let copyID: UUID? }
    let sourceStarts: Int
    let registeredRecords: Int
    let registeredCopies: Int
    let completeFiles: Int
    let uniqueCompleteInodes: Int
    let allBytesMatch: Bool
    let titlePreserved: Bool
    let operations: [Operation]
}
private final class ProducerCrashFixture {
    let root: URL
    let executable: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-c2-publication-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let marker = root.appendingPathComponent(".koe-c2-publication-test-v1")
        try Data("koe-c2-publication-test-v1\n".utf8).write(to: marker, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath: marker.path)
        var apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<3 { apple.deleteLastPathComponent() }
        executable = apple.appendingPathComponent("KoeCLI/.build/debug/KoeCLI")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw ProducerCrashSetupFailure() }
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func request(_ scenario: String) throws {
        let next = root.appendingPathComponent(".request-next.json"), target = root.appendingPathComponent("request.json")
        try JSONSerialization.data(withJSONObject: ["version":1,"mode":"asyncCriticalSection","scenario":scenario]).write(to: next, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath: next.path)
        guard rename(next.path, target.path) == 0 else { throw ProducerCrashSetupFailure() }
    }
    func killAtActualBoundary(_ scenario: String, boundary: String, isolation: isolated (any Actor)? = #isolation) async throws {
        try request(scenario)
        var launch = StoreParentLaunch(executable: executable,
            arguments: ["--c2-managed-publication-test-v1",root.path], sandbox: root, seconds: 10)
        launch.killAtReady = Data("C2_MANAGED_READY \(boundary)\n".utf8)
        launch.exitSecondsAfterReady = 5
        defer { withExtendedLifetime(self) {} }
        let observation = try await StoreParentProcessSupport.run(launch)
        guard observation.reason == .uncaughtSignal, observation.status == SIGKILL else { throw ProducerCrashSetupFailure() }
    }

    func recover(_ ordinal: Int, isolation: isolated (any Actor)? = #isolation) async throws -> CrashRecovery {
        try request(ordinal == 1 ? "recover1" : "recover2")
        let launch = StoreParentLaunch(executable: executable,
            arguments: ["--c2-managed-publication-test-v1",root.path], sandbox: root, seconds: 10)
        let resultURL = root.appendingPathComponent("recovery-\(ordinal).json")
        defer { withExtendedLifetime(self) {} }
        let observation = try await StoreParentProcessSupport.run(launch)
        let data = observation.stdout, error = observation.stderr
        guard observation.status == 0, error.isEmpty, data == Data("C2_MANAGED status=reconciled\n".utf8) else { throw ProducerCrashSetupFailure() }
        return try JSONDecoder().decode(CrashRecovery.self, from: Data(contentsOf: resultURL))
    }
}
@Suite(.serialized, .storeExecutor) struct DownloadProducerCrashTests {
    @Test(arguments: ["crashIntentBefore","crashIntentAfter","crashReceiptBefore","crashReceiptAfter","crashBeforePublication","crashLinkedBeforeUnlink","crashDirectorySynced","crashReuseBeforeDiscard","crashTransactionBeforeCommit","crashTransactionCommitted","crashCompletionBefore","crashCompletionAfter"])
    func actualProducerIsKilledAtTheProductionBoundaryAndTwoNewProcessesConverge(scenario: String) async throws {
        let boundaries = ["crashIntentBefore":"intentBefore","crashIntentAfter":"intentAfter","crashReceiptBefore":"receiptBefore","crashReceiptAfter":"receiptAfter","crashBeforePublication":"beforePublication","crashLinkedBeforeUnlink":"linkedBeforeUnlink","crashDirectorySynced":"directorySynced","crashReuseBeforeDiscard":"reuseBeforeDiscard","crashTransactionBeforeCommit":"transactionBeforeCommit","crashTransactionCommitted":"transactionCommitted","crashCompletionBefore":"beforeCompletion","crashCompletionAfter":"completionAfter"]
        let fixture = try ProducerCrashFixture()
        try await fixture.killAtActualBoundary(scenario, boundary: try #require(boundaries[scenario]))
        let producer = try JSONDecoder().decode(CrashProducerIdentity.self, from: Data(contentsOf: fixture.root.appendingPathComponent("producer.json")))
        let expectedOperation = try #require(producer.operationID)
        let first = try await fixture.recover(1), second = try await fixture.recover(2)
        #expect(first.sourceStarts == 0 && second.sourceStarts == 0)
        #expect(first.operations == second.operations)
        #expect(first.registeredRecords == second.registeredRecords && first.registeredCopies == second.registeredCopies)
        #expect(first.allBytesMatch && second.allBytesMatch && first.titlePreserved && second.titlePreserved)
        let unpublished = ["crashIntentBefore","crashIntentAfter","crashReceiptBefore","crashReceiptAfter","crashBeforePublication"].contains(scenario)
        let noFile = ["crashIntentBefore","crashIntentAfter"].contains(scenario)
        let event = ["crashCompletionBefore","crashCompletionAfter"].contains(scenario)
        let expectedFiles = noFile ? 0 : (unpublished || event ? 1 : 2)
        #expect(first.registeredRecords == (unpublished ? 0 : 1))
        #expect(first.registeredCopies == (unpublished ? 0 : 1))
        #expect(first.completeFiles == expectedFiles && second.completeFiles == expectedFiles)
        #expect(first.uniqueCompleteInodes == (noFile ? 0 : (scenario == "crashReuseBeforeDiscard" ? 2 : 1)))
        #expect(first.operations.count == (scenario == "crashIntentBefore" ? 0 : 1))
        if scenario != "crashIntentBefore" { #expect(first.operations.first?.operationID == expectedOperation) }
        if unpublished { #expect(first.operations.allSatisfy { $0.state == "pendingReview" }) }
        else { #expect(first.operations.allSatisfy { $0.state == "registered" }) }
    }
}
#endif
