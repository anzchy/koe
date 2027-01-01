#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing
import KoeStore
import KoeDownload

private enum ExperimentChildFailure: Error { case helperNotBuilt, launchFailure, watchdog }
private struct ExperimentChildResult: Decodable, Sendable {
    struct Interval: Decodable, Sendable { let phase: String; let started: Double; let ended: Double; let synchronousBlockedSeconds: Double? }
    let libraryID: LibraryID
    let outcome: String
    let candidate: String
    let scenario: String
    let callbacks: [Interval]
    let adapterCalls: [Interval]
    let getterReturnedBeforeRelease: Bool?
    let cancelObservedBeforeRelease: Bool?
    let cancelReturnedBeforeRelease: Bool?
    let cancelReturned: Bool
    let sourceStarts: Int
    let nextSendAfterCancelRequest: Bool
    let registeredAtEnd: Int
    let physicalCopies: Int
    let completeParts: Int
    let allObservedFilesIntact: Bool
    let failures: [String]
}
private struct ExperimentExit: Sendable { let terminationStatus: Int32 }
private final class ExperimentChildFixture {
    let root: URL
    private let scenario: String
    init(mode: String, scenario: String) throws {
        self.scenario = scenario
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-c2-publication-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for (name, bytes) in [(".koe-c2-publication-test-v1", Data("koe-c2-publication-test-v1\n".utf8)),
                              ("request.json", try JSONSerialization.data(withJSONObject: ["version":1,"mode":mode,"scenario":scenario]))] {
            let path = root.appendingPathComponent(name)
            try bytes.write(to: path, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath: path.path)
        }
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func run(isolation: isolated (any Actor)? = #isolation) async throws -> ExperimentChildResult {
        var apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<3 { apple.deleteLastPathComponent() }
        let executable = apple.appendingPathComponent("KoeCLI/.build/debug/KoeCLI")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw ExperimentChildFailure.helperNotBuilt }
        let launch = StoreParentLaunch(executable: executable,
            arguments: ["--c2-publication-test-v1",root.path], sandbox: root, seconds: 10)
        defer { withExtendedLifetime(self) {} }
        let observation = try await StoreParentProcessSupport.run(launch)
        let stdout = observation.stdout, stderr = observation.stderr
        // child is a closed Sendable observation, never a Process on this task.
        let child = ExperimentExit(terminationStatus: observation.status)
        #expect(child.terminationStatus == 0 && stderr.isEmpty)
        #expect(stdout == Data(((scenario == "getterReentry" ? "C2_REENTRY_SUBMITTED\n" : "") + "C2_PUBLICATION outcome=observed\n").utf8))
        return try JSONDecoder().decode(ExperimentChildResult.self, from: Data(contentsOf: root.appendingPathComponent("result.json")))
    }
}
@Suite(.storeExecutor) struct DownloadHandoffExperimentTests {
    @Test(arguments: ["synchronousThreadBridge","asyncCriticalSection"])
    func ordinaryCandidatesReallyPublishAndRegisterTheSameTwoSyntheticInputs(mode: String) async throws {
        let fixture = try ExperimentChildFixture(mode: mode, scenario: "ordinary")
        let result = try await fixture.run()
        #expect(result.candidate == mode && result.outcome == "observed" && result.failures.isEmpty)
        #expect(result.sourceStarts == 2 && result.registeredAtEnd == 2)
        #expect(result.physicalCopies == 2 && result.completeParts == 2 && result.allObservedFilesIntact)
        #expect(!result.callbacks.isEmpty && !result.adapterCalls.isEmpty)
        #expect(result.callbacks.allSatisfy { $0.ended >= $0.started })
        if mode == "synchronousThreadBridge" { #expect(result.callbacks.allSatisfy { $0.synchronousBlockedSeconds != nil }) }
        else { #expect(result.callbacks.allSatisfy { $0.synchronousBlockedSeconds == nil }) }
        // Independent public-library reopen in the parent, not only a child flag.
        let root = try ManagedLibraryRoot(location: fixture.root.appendingPathComponent("library"), libraryID: result.libraryID)
        let library = try await KoeLibrary.open(.openExisting(root))
        var records = 0
        for index in 1...2 {
            records += try await library.candidates(matching: .init(id: SourceID(), verifiedSerial: "SYNTHETIC-C1-PUBLICATION-EXPERIMENT",
                originalName: "synthetic-publication-\(index)", recordedTime: "20260101000000", byteCount: 73)).count
        }
        #expect(records == 2)
        await library.close()
    }
    @Test func asyncActualQueueGetterReentersTheRealReceiptCallback() async throws {
        let fixture = try ExperimentChildFixture(mode: "asyncCriticalSection", scenario: "getterReentry")
        let result = try await fixture.run()
        #expect(result.outcome == "observed" && result.allObservedFilesIntact)
        #expect(result.getterReturnedBeforeRelease == true)
        // The sync cycle is run by the explicit measurement driver, outside the
        // passing suite. A killed/hung child is NOT accepted as a control PASS.
    }
    @Test(arguments: ["cancelReceipt","cancelRegistration"])
    func optInAsyncQueueBarrierJoinsCancellationUntilTheRealBoundaryOwnerFinishes(scenario: String) async throws {
        let fixture = try ExperimentChildFixture(mode: "asyncCriticalSection", scenario: scenario)
        let result = try await fixture.run()
        #expect(result.outcome == "observed" && result.failures.isEmpty)
        #expect(result.sourceStarts == 1 && !result.nextSendAfterCancelRequest)
        #expect(result.cancelObservedBeforeRelease == true && result.cancelReturnedBeforeRelease == false && result.cancelReturned)
        #expect(result.physicalCopies == 1 && result.completeParts == 1 && result.allObservedFilesIntact)
    }
}
#endif
