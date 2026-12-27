#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing

private enum CLIHarnessIssue: Error { case helperNotBuilt, launchFailure, deadline }
private func cliRun(_ arguments: [String]) throws -> (Int32, Data, Data) {
    var package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0..<2 { package.deleteLastPathComponent() }
    let executable = package.appendingPathComponent(".build/debug/KoeCLI")
    guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw CLIHarnessIssue.helperNotBuilt }
    let process = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
    process.executableURL = executable; process.arguments = arguments
    process.standardOutput = output; process.standardError = errors
    process.terminationHandler = { _ in ended.signal() }
    do {
        try process.run(); try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
    } catch { throw CLIHarnessIssue.launchFailure }
    guard ended.wait(timeout: .now() + 5) == .success else {
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        throw CLIHarnessIssue.deadline
    }
    return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile(), errors.fileHandleForReading.readDataToEndOfFile())
}
@Suite struct KoeCLICompatibilityTests {
    @Test func originalContractPathInvocationStillReplaysNineLists() throws {
        var repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<5 { repository.deleteLastPathComponent() }
        let contract = repository.appendingPathComponent("contracts/p0/v1/receive.json")
        let result = try cliRun([contract.path])
        let replayed = result.0 == 0 && String(decoding: result.1, as: UTF8.self).contains("Lists: 9/9 matched.")
        #expect(replayed)
    }
    @Test func libraryCommandRequiresExplicitRootAndIdentity() throws {
        let result = try cliRun(["library", "inspect"])
        let refused = result.0 != 0
        #expect(refused)
        let json = try JSONSerialization.jsonObject(with: result.2) as? [String: Any]
        let keys = json.map { Set($0.keys) == ["version", "phase", "issue"] } ?? false
        #expect(keys)
    }
    @Test func fixtureEntryRefusesMissingSandboxMarker() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koe-c1-unmarked-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let response = root.appendingPathComponent("response.json")
        let result = try cliRun(["--store-test-v1", root.path, root.appendingPathComponent("request.json").path, response.path])
        let refused = result.0 != 0 && !FileManager.default.fileExists(atPath: response.path)
        #expect(refused)
        let hidden = !String(decoding: result.2, as: UTF8.self).contains(root.path)
        #expect(hidden)
    }
}
#endif
