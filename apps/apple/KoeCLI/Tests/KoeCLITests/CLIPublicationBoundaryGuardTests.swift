#if os(macOS)
import Foundation
import Testing

private struct PublicationGuardRoot {
    let root: URL
    init(location: URL? = nil, marker: Bool = true, request: String = "{\"version\":1,\"mode\":\"asyncCriticalSection\",\"scenario\":\"ordinary\"}") throws {
        root = location ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("koe-c2-publication-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if marker { try Self.write(Data("koe-c2-publication-test-v1\n".utf8), root.appendingPathComponent(".koe-c2-publication-test-v1")) }
        try Self.write(Data(request.utf8), root.appendingPathComponent("request.json"))
    }
    static func write(_ data: Data, _ path: URL) throws {
        try data.write(to: path, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
}
@Suite struct CLIPublicationBoundaryGuardTests {
    private func refused(_ root: URL) throws {
        let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let response = try cliRun(["--c2-publication-test-v1", root.path])
        #expect(response.0 == 78)
        #expect(response.1.isEmpty && response.2 == Data("C2_PUBLICATION_REFUSED\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("library").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("result.json").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == before)
    }
    @Test func missingMarkerRefusesBeforeLibraryOrResultCreation() throws {
        let fixture = try PublicationGuardRoot(marker: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try refused(fixture.root)
    }
    @Test func outOfAllowedTemporaryRootRefusesEvenWithValidMarkerAndRequest() throws {
        var repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<5 { repository.deleteLastPathComponent() }
        let parent = repository.appendingPathComponent(".koe-evidence", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let fixture = try PublicationGuardRoot(location: parent.appendingPathComponent("koe-c2-publication-" + UUID().uuidString, isDirectory: true))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try refused(fixture.root)
    }
    @Test func symlinkMarkerRefusesWithoutFollowingOrChangingTheTarget() throws {
        let fixture = try PublicationGuardRoot(marker: false), target = fixture.root.deletingLastPathComponent().appendingPathComponent("koe-c2-marker-sentinel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture.root); try? FileManager.default.removeItem(at: target) }
        let bytes = Data("koe-c2-publication-test-v1\n".utf8)
        try PublicationGuardRoot.write(bytes, target)
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent(".koe-c2-publication-test-v1"), withDestinationURL: target)
        try refused(fixture.root)
        #expect(try Data(contentsOf: target) == bytes)
    }
    @Test func hardLinkedMarkerRefusesWithoutChangingEitherOwnedAlias() throws {
        let fixture = try PublicationGuardRoot()
        let alias = fixture.root.deletingLastPathComponent().appendingPathComponent("koe-c2-marker-alias-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: alias); try? FileManager.default.removeItem(at: fixture.root) }
        let marker = fixture.root.appendingPathComponent(".koe-c2-publication-test-v1")
        try FileManager.default.linkItem(at: marker, to: alias)
        try refused(fixture.root)
        #expect(try Data(contentsOf: alias) == Data("koe-c2-publication-test-v1\n".utf8))
    }
    @Test func invalidRequestRefusesBeforeAnyExperimentFilesAreCreated() throws {
        let fixture = try PublicationGuardRoot(request: "{\"version\":1,\"mode\":\"not-a-candidate\",\"scenario\":\"ordinary\"}")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try refused(fixture.root)
    }
    @Test func validIsolatedFixtureActuallyReachesTheExecutableAndStoresMeasuredResults() throws {
        let fixture = try PublicationGuardRoot()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let response = try cliRun(["--c2-publication-test-v1", fixture.root.path])
        #expect(response.0 == 0 && response.2.isEmpty)
        #expect(response.1 == Data("C2_PUBLICATION outcome=observed\n".utf8))
        let value = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.root.appendingPathComponent("result.json"))) as? [String: Any])
        #expect(value["outcome"] as? String == "observed")
        #expect(value["sourceStarts"] as? Int == 2 && value["registeredAtEnd"] as? Int == 2)
        #expect(value["allObservedFilesIntact"] as? Bool == true)
        #expect((value["callbacks"] as? [[String: Any]])?.isEmpty == false)
        #expect(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("library/state/library.sqlite").path))
    }
}
#endif
