#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing

// Runs the prebuilt RetentionProcessHarness. Nothing here mounts or fills a volume,
// and no result is evidence of real ENOSPC. Exit 64 means the shared entry point
// does not route C6 commands yet: a setup failure, not a behavioural one.
private enum SafetySetup: Error { case helperNotBuilt, notRouted, deadline }
private struct FillReply: Decodable {
    let outcome: String, simulated: Bool, realENOSPC: Bool, bytesWritten: Int, attempts: Int, shortWrites: Int, systemCode: Int32, cleanup: String
}
private struct CaseReply: Decodable { let fill: FillReply, stop: String?, stagesStarted: Int }
private struct SelfCheckReply: Decodable {
    let schema: String, evidence: String
    let fills: [String: CaseReply], volumes: [String: String], markers: [String: Bool], outputs: [String: String]
}
private final class SafetySandbox {
    let url: URL
    init(marker: Bool = true) throws {
        url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-c6-selfcheck-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if marker { try Data("koe-c6-selfcheck-v1\n".utf8).write(to: url.appendingPathComponent(".koe-c6-selfcheck-v1")) }
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func path(_ name: String) -> String { url.appendingPathComponent(name).path }
    func names(_ name: String) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: path(name)).sorted() }
    func bytes(_ name: String) throws -> Data { try Data(contentsOf: url.appendingPathComponent(name)) }
    func selfCheck() async throws -> SelfCheckReply {
        let end = try await harness(["--c6-controlled-space-selfcheck-v1", url.path, path("report.json")])
        #expect(end.code == 0 && end.output == "C6_SELFCHECK_FACTS_WRITTEN\n" && end.diagnostic.isEmpty)
        return try JSONDecoder().decode(SelfCheckReply.self, from: bytes("report.json"))
    }
}
private func harness(_ arguments: [String]) async throws -> (code: Int32, output: String, diagnostic: String) {
    try await StoreTestBlocking.run { try harnessOnWorker(arguments) }
}
// Synchronous ONLY on StoreTestBlocking.
private func harnessOnWorker(_ arguments: [String]) throws -> (code: Int32, output: String, diagnostic: String) {
    var package = URL(fileURLWithPath: #filePath); for _ in 0..<3 { package.deleteLastPathComponent() }
    let child = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
    child.executableURL = package.appendingPathComponent(".build/debug/RetentionProcessHarness"); child.arguments = arguments
    guard FileManager.default.isExecutableFile(atPath: child.executableURL!.path) else { throw SafetySetup.helperNotBuilt }
    child.standardInput = FileHandle.nullDevice; child.standardOutput = output; child.standardError = errors
    child.terminationHandler = { _ in ended.signal() }
    try child.run()
    guard ended.wait(timeout: .now() + 20) == .success else {
        if child.isRunning { kill(child.processIdentifier, SIGKILL) } // only this owned child
        throw SafetySetup.deadline
    }
    guard child.terminationStatus != 64 else { throw SafetySetup.notRouted }
    return (child.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}
private struct FillExpectation {
    let name: String, outcome: String, written: Int, attempts: Int?, code: Int32, cleanup: String, stop: String?
    init(_ name: String, _ outcome: String, written: Int, attempts: Int?, code: Int32 = 0, cleanup: String = "removed", stop: String?) {
        self.name = name; self.outcome = outcome; self.written = written; self.attempts = attempts; self.code = code; self.cleanup = cleanup; self.stop = stop
    }
}

@Suite(.serialized, .storeExecutor) struct C6HarnessSafetyTests {
    private static let sentinel = Data("not-created-by-the-filler".utf8)

    // Budget 16,384 bytes, 64 attempts, 3 zero writes, 8 interruptions; 4,096 then 512 byte writes.
    @Test func everyWriteLimitAndErrorStopsBeforeTheNextStage() async throws {
        let sandbox = try SafetySandbox(), reply = try await sandbox.selfCheck()
        #expect(reply.schema == "koe-c6-selfcheck-v1" && reply.evidence == "simulated")
        let expected: [FillExpectation] = [
            .init("simulatedFull", "noSpace", written: 6_144, attempts: 4, code: ENOSPC, stop: nil),
            .init("budget", "budgetExhausted", written: 16_384, attempts: 4, stop: "fill.budgetExhausted"),
            .init("shortWrites", "budgetExhausted", written: 16_384, attempts: nil, stop: "fill.budgetExhausted"),
            .init("tinyWrites", "attemptsExhausted", written: 64, attempts: 64, stop: "fill.attemptsExhausted"),
            .init("zeroProgress", "zeroProgress", written: 0, attempts: 3, stop: "fill.zeroProgress"),
            .init("interrupted", "interruptedTooOften", written: 0, attempts: 8, stop: "fill.interruptedTooOften"),
            .init("ioError", "writeFailed", written: 4_096, attempts: 2, code: EIO, stop: "fill.writeFailed"),
            .init("ioErrorAfterFull", "writeFailed", written: 0, attempts: 2, code: EIO, stop: "fill.writeFailed"),
            .init("syncIOError", "syncFailed", written: 4_096, attempts: 3, code: EIO, stop: "fill.syncFailed"),
            .init("syncNoSpace", "syncFailed", written: 4_096, attempts: 3, code: ENOSPC, stop: "fill.syncFailed"),
            .init("syncInterrupted", "syncFailed", written: 4_096, attempts: 3, code: EINTR, stop: "fill.syncFailed")
        ]
        for value in expected {
            let actual = try #require(reply.fills[value.name]), name = Comment(rawValue: value.name)
            #expect(actual.fill.outcome == value.outcome, name)
            #expect(actual.fill.bytesWritten == value.written, name)
            if let attempts = value.attempts { #expect(actual.fill.attempts == attempts, name) }
            #expect(actual.fill.systemCode == value.code, name)
            #expect(actual.fill.cleanup == value.cleanup, name)
            #expect(actual.stop == value.stop, name)
            #expect(actual.stagesStarted == (value.stop == nil ? 2 : 1), name)
            #expect(try sandbox.names(value.name).isEmpty, name) // its own filler, and nothing else, is gone
        }
        #expect(reply.fills["simulatedFull"]?.fill.shortWrites == 1)
        #expect((reply.fills["shortWrites"]?.fill.shortWrites ?? 0) > 0)
        #expect(reply.fills.count == 17)
        #expect(reply.fills.values.allSatisfy { $0.fill.simulated && !$0.fill.realENOSPC }) // simulation never becomes evidence
    }

    @Test func cleanupTouchesOnlyTheObjectThisRunCreated() async throws {
        let sandbox = try SafetySandbox(), reply = try await sandbox.selfCheck()
        for name in ["existingFile", "existingLink"] {
            let actual = try #require(reply.fills[name])
            #expect(actual.fill.outcome == "createRefused" && actual.fill.bytesWritten == 0 && actual.fill.cleanup == "notOwned", Comment(rawValue: name))
            #expect(actual.stop == "fill.createRefused" && actual.stagesStarted == 1, Comment(rawValue: name))
        }
        #expect(try sandbox.names("existingFile") == ["filler-first"])
        #expect(try sandbox.bytes("existingFile/filler-first") == Self.sentinel)
        #expect(try sandbox.names("existingLink") == ["filler-first", "target"])
        #expect(try sandbox.bytes("existingLink/target") == Self.sentinel)

        for (name, cleanup) in [("replacedBeforeCleanup", "identityChanged"), ("linkedBeforeCleanup", "identityChanged"), ("cleanupDenied", "unlinkFailed")] {
            let actual = try #require(reply.fills[name])
            #expect(actual.fill.outcome == "noSpace" && actual.fill.cleanup == cleanup, Comment(rawValue: name))
            #expect(actual.stop == "cleanup." + cleanup && actual.stagesStarted == 1, Comment(rawValue: name))
        }
        #expect(try sandbox.names("replacedBeforeCleanup") == ["filler-first", "moved"])
        #expect(try sandbox.bytes("replacedBeforeCleanup/filler-first") == Self.sentinel)
        #expect(try sandbox.bytes("replacedBeforeCleanup/moved").count == 4_096) // kept, not truncated
        #expect(try sandbox.names("linkedBeforeCleanup") == ["filler-first", "second-name"])
        #expect(try sandbox.bytes("linkedBeforeCleanup/second-name").count == 4_096)
        #expect(try sandbox.names("cleanupDenied") == ["filler-first"])
        #expect(try sandbox.bytes("cleanupDenied/filler-first").count == 4_096)

        let replaced = try #require(reply.fills["directoryReplaced"])
        #expect(replaced.fill.outcome == "identityChanged" && replaced.fill.bytesWritten == 4_096 && replaced.fill.attempts == 1)
        #expect(replaced.fill.cleanup == "identityChanged" && replaced.stop == "fill.identityChanged" && replaced.stagesStarted == 1)
        #expect(try sandbox.names("directoryReplaced") == ["filler-first"])
        #expect(try sandbox.bytes("directoryReplaced/filler-first") == Self.sentinel)
        #expect(try sandbox.bytes("directoryReplaced-moved/filler-first").count == 4_096)
    }

    @Test func volumeMarkerAndReportRulesRefuseEverythingButTheNamedSmallVolume() async throws {
        let reply = try await SafetySandbox().selfCheck()
        #expect(reply.volumes == ["good": "accepted", "largestAllowed": "accepted", "similarDiskNumber": "accepted",
            "oneByteTooLarge": "tooLarge", "overflowedSize": "tooLarge", "rootFileSystem": "systemVolume", "systemDevice": "systemVolume",
            "notMountPoint": "notMountPoint", "otherImage": "wrongSource", "networkSource": "wrongSource", "systemContainer": "systemDisk",
            "wrongFileSystem": "wrongFileSystem", "readOnly": "readOnly", "reportOnVolume": "outputOnVolume"])
        #expect(reply.markers == ["exact": true, "missing": false, "wrongBytes": false, "longer": false, "shorter": false,
                                  "link": false, "twoNames": false, "pipe": false, "directory": false])
        #expect(reply.outputs == ["fresh": "accepted", "existing": "outputExists", "danglingLink": "outputExists", "linkedParent": "outputParent",
                                  "sharedParent": "outputParent", "missingParent": "outputParent", "relative": "outputPath", "noName": "outputPath"])
    }

    // The real command itself, only against places it must refuse.
    @Test func realCommandRefusesUnqualifiedPlacesWithoutWriting() async throws {
        let sandbox = try SafetySandbox(marker: false), ordinary = sandbox.url.appendingPathComponent("ordinary")
        try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("koe-c6-controlled-space-v1\n".utf8).write(to: ordinary.appendingPathComponent(".koe-c6-controlled-space-v1"))
        try Self.sentinel.write(to: sandbox.url.appendingPathComponent("existing.json"))
        let real = "--c6-controlled-space-v2", report = sandbox.path("report.json"), device = "/dev/disk4095s1"
        let refused: [([String], Set<String>)] = [
            ([real, ordinary.path, device, report], ["systemVolume", "notMountPoint"]), // depends on where the temporary directory lives
            ([real, "/", device, report], ["notDirectory", "systemVolume"]),
            ([real, "/System/Volumes/Data", device, report], ["notDirectory", "systemVolume"]),
            ([real, ordinary.path, device, sandbox.path("existing.json")], ["outputExists"]),
            ([real, ordinary.path, report], ["arguments"]),
            (["--c6-controlled-space-v1", ordinary.path, report], ["arguments"]),
            (["--c6-controlled-space-selfcheck-v1", sandbox.url.path, report], ["sandbox"])
        ]
        for (arguments, reasons) in refused {
            let end = try await harness(arguments), words = end.diagnostic.split(separator: "\n").first?.split(separator: " ").map(String.init) ?? []
            #expect(end.code == 78 && end.output.isEmpty, Comment(rawValue: arguments[0]))
            #expect(words.count == 2 && words[0] == "C6_REFUSED" && reasons.contains(words[1]), Comment(rawValue: end.diagnostic))
        }
        #expect(try sandbox.names("") == ["existing.json", "ordinary"])
        #expect(try sandbox.names("ordinary") == [".koe-c6-controlled-space-v1"])
        #expect(try sandbox.bytes("existing.json") == Self.sentinel)
    }
}
#endif
