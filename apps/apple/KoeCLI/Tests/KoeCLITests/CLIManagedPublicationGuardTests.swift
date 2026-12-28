#if os(macOS)
import Foundation
import Testing

private final class ManagedGuardRoot {
    let root: URL
    init(marker: Bool = true, scenario: String = "ordinary", mode: String = "asyncCriticalSection") throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-c2-publication-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
        let files: [(String,Data)] = [("request.json",try JSONSerialization.data(withJSONObject: ["version":1,"mode":mode,"scenario":scenario]))]
            + (marker ? [(".koe-c2-publication-test-v1",Data("koe-c2-publication-test-v1\n".utf8))] : [])
        for (name,data) in files {
            let file = root.appendingPathComponent(name)
            try data.write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath: file.path)
        }
    }
    deinit { try? FileManager.default.removeItem(at: root) }
}
@Suite struct CLIManagedPublicationGuardTests {
    @Test func managedEntryStillRefusesMissingMarkerBeforeCreatingLibraryOrResult() throws {
        let fixture = try ManagedGuardRoot(marker:false)
        let result = try cliRun(["--c2-managed-publication-test-v1",fixture.root.path])
        #expect(result.0 == 78 && result.1.isEmpty && result.2 == Data("C2_PUBLICATION_REFUSED\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("library").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("result.json").path))
    }
    @Test func managedEntryCannotSelectTheRejectedSynchronousCandidate() throws {
        let fixture = try ManagedGuardRoot(mode:"synchronousThreadBridge")
        let result = try cliRun(["--c2-managed-publication-test-v1",fixture.root.path])
        #expect(result.0 == 78 && result.2 == Data("C2_PUBLICATION_REFUSED\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("library").path))
    }
    @Test func recoveryCannotCreateAFakeExistingLibraryOrGuessProducerIdentity() throws {
        let fixture = try ManagedGuardRoot(scenario:"recover1")
        let result = try cliRun(["--c2-managed-publication-test-v1",fixture.root.path])
        #expect(result.0 == 78 && result.2 == Data("C2_PUBLICATION_REFUSED\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("library").path))
    }
    @Test func ordinaryManagedEntryRequiresRegistrationAndActualSuccessfulPublicationSyncs() throws {
        let fixture = try ManagedGuardRoot()
        let result = try cliRun(["--c2-managed-publication-test-v1",fixture.root.path])
        #expect(result.0 == 0 && result.2.isEmpty && result.1 == Data("C2_MANAGED status=registered\n".utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.root.appendingPathComponent("result.json"))) as? [String:Any])
        #expect(object["status"] as? String == "registered")
        #expect(object["sourceStarts"] as? Int == 2 && object["registeredRecords"] as? Int == 2)
        #expect(object["registeredCopies"] as? Int == 2 && object["uniqueCompleteInodes"] as? Int == 2)
        #expect(object["allBytesMatch"] as? Bool == true)
        #expect((object["successfulPublicationSyncs"] as? Int ?? 0) >= 2)
    }
    @Test func heldRealDatabasePausesAfterFirstSavedFileWithoutCallingItRegistered() throws {
        let fixture = try ManagedGuardRoot(scenario:"heldDatabase")
        let result = try cliRun(["--c2-managed-publication-test-v1",fixture.root.path])
        #expect(result.0 == 0 && result.1 == Data("C2_MANAGED status=pending\n".utf8) && result.2.isEmpty)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.root.appendingPathComponent("result.json"))) as? [String:Any])
        #expect(object["sourceStarts"] as? Int == 1 && object["registeredRecords"] as? Int == 0)
        #expect(object["allBytesMatch"] as? Bool == true)
        #expect((object["completeFiles"] as? Int ?? 0) >= 1)
    }
}
#endif
