#if os(macOS)
import Foundation
import Darwin
import Testing
@testable import KoeStore

// The existing C2 producer (KoeCLI, prebuilt) is SIGKILLed at a real production
// boundary. This process then reopens the library the dead writer left behind.
private struct KillSetupFailure: Error {}
private struct KilledProducer: Decodable { let libraryID: LibraryID; let operationID: UUID? }
private final class KillFixture {
    let root: URL
    private(set) var reference: ManagedLibraryRoot!
    private(set) var operation: OperationID!
    init(_ scenario: String, boundary: String) async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-c2-publication-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for (name, data) in [(".koe-c2-publication-test-v1", Data("koe-c2-publication-test-v1\n".utf8)),
                             ("request.json", try JSONSerialization.data(withJSONObject: ["version": 1, "mode": "asyncCriticalSection", "scenario": scenario]))] {
            let url = root.appendingPathComponent(name); try data.write(to: url, options: .withoutOverwriting)
            guard chmod(url.path, 0o600) == 0 else { throw KillSetupFailure() }
        }
        var apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<3 { apple.deleteLastPathComponent() }
        let executable = apple.appendingPathComponent("KoeCLI/.build/debug/KoeCLI")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw KillSetupFailure() }
        var launch = StoreParentLaunch(executable: executable,
            arguments: ["--c2-managed-publication-test-v1", root.path], sandbox: root, seconds: 10)
        launch.killAtReady = Data("C2_MANAGED_READY \(boundary)\n".utf8)
        launch.exitSecondsAfterReady = 5
        // Timeout or early exit throws: a broken setup, never crash evidence.
        let observation = try await StoreParentProcessSupport.run(launch)
        guard observation.reason == .uncaughtSignal, observation.status == SIGKILL else { throw KillSetupFailure() }
        let info = try JSONDecoder().decode(KilledProducer.self, from: Data(contentsOf: root.appendingPathComponent("producer.json")))
        guard let id = info.operationID else { throw KillSetupFailure() }
        operation = OperationID(id)
        reference = try ManagedLibraryRoot(location: root.appendingPathComponent("library"), libraryID: info.libraryID)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    var audio: URL { LibraryLayout(root: reference).audioDirectory }
}
private struct KillCase: Sendable, CustomTestStringConvertible {
    let scenario: String
    let boundary: String
    let left: RepairFiles
    let rows: [Int]
    let cleaned: RepairFiles
    var testDescription: String { scenario }
    static let all: [KillCase] = [
        .init(scenario: "crashReceiptAfter", boundary: "receiptAfter", left: .init(partials: 1, formals: 0, inodes: 1), rows: [0, 0, 0], cleaned: .init(partials: 1, formals: 0, inodes: 1)),
        .init(scenario: "crashBeforePublication", boundary: "beforePublication", left: .init(partials: 1, formals: 0, inodes: 1), rows: [0, 0, 0], cleaned: .init(partials: 1, formals: 0, inodes: 1)),
        .init(scenario: "crashLinkedBeforeUnlink", boundary: "linkedBeforeUnlink", left: .init(partials: 1, formals: 1, inodes: 1), rows: [1, 1, 1], cleaned: .init(partials: 0, formals: 1, inodes: 1)),
        .init(scenario: "crashDirectorySynced", boundary: "directorySynced", left: .init(partials: 1, formals: 1, inodes: 1), rows: [1, 1, 1], cleaned: .init(partials: 0, formals: 1, inodes: 1)),
        .init(scenario: "crashTransactionCommitted", boundary: "transactionCommitted", left: .init(partials: 1, formals: 1, inodes: 1), rows: [1, 1, 1], cleaned: .init(partials: 0, formals: 1, inodes: 1)),
        .init(scenario: "crashReuseBeforeDiscard", boundary: "reuseBeforeDiscard", left: .init(partials: 1, formals: 1, inodes: 2), rows: [1, 1, 2], cleaned: .init(partials: 0, formals: 1, inodes: 1))
    ]
}

@Suite(.serialized, .storeExecutor) struct LocalRepairProcessTests {
    @Test(arguments: KillCase.all)
    private func reopenAfterSIGKILLRegistersOnceAndLeavesExactFileCounts(value: KillCase) async throws {
        let fixture = try await KillFixture(value.scenario, boundary: value.boundary)
        #expect(try repairFiles(fixture.audio) == value.left)
        for _ in 0..<2 { // two independent openings must converge on the same facts
            let library = try await KoeLibrary.open(.openExisting(fixture.reference)), repair = LocalRepair(library: library)
            _ = try await repair.recheck(); let report = try await repair.recheck()
            #expect(try await repairRows(library) == value.rows)
            #expect(report.unattributedTemporaries == 0 && report.unattributedFiles == 0)
            for item in report.items { _ = try await repair.cleanRedundantTemporary(item.operationID) }
            #expect(try repairFiles(fixture.audio) == value.cleaned)
            #expect(try await repairRows(library) == value.rows)
            await library.close()
        }
    }
    @Test func killedReuseKeepsTheOnlyCompleteFileWhenTheOriginalIsGoneAtReopen() async throws {
        let fixture = try await KillFixture("crashReuseBeforeDiscard", boundary: "reuseBeforeDiscard")
        let formal = try #require(FileManager.default.contentsOfDirectory(atPath: fixture.audio.path).first { $0.hasSuffix(".ogg") })
        let away = fixture.root.appendingPathComponent("moved-original.ogg")
        try FileManager.default.moveItem(at: fixture.audio.appendingPathComponent(formal), to: away)
        let library = try await KoeLibrary.open(.openExisting(fixture.reference)), repair = LocalRepair(library: library)
        #expect(try await repair.recheck().items.first?.action == .reviewLocally)
        #expect(try await repair.cleanRedundantTemporary(fixture.operation).outcome == .retained(.formalCopyUnverified))
        #expect(try repairFiles(fixture.audio) == .init(partials: 1, formals: 0, inodes: 1))
        try FileManager.default.moveItem(at: away, to: fixture.audio.appendingPathComponent(formal))
        #expect(try await repair.cleanRedundantTemporary(fixture.operation).outcome == .removed)
        #expect(try repairFiles(fixture.audio) == .init(partials: 0, formals: 1, inodes: 1))
        await library.close()
    }
}
#endif
