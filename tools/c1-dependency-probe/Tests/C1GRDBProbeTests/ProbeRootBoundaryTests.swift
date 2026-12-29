import Foundation
import Testing
@testable import C1GRDBProbe

private func boundaryContainer() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("c1-grdb-boundary-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return root
}
@Suite struct ProbeRootBoundaryTests {
    @Test func cliPrivateTmpSpellingSupportsRealWriteCloseAndRead() throws {
        // Same literal parent and URL construction as run.sh mktemp + CLI.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("c1-grdb-synthetic-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try CapabilityProbe.prepare(root: root)
        try CapabilityProbe.seed(root: root)
        try CapabilityProbe.verify(root: root)
    }
    @Test func allowedRootItselfPrefixSiblingAndArbitraryRootStayRejected() {
        // Rejection must happen before inspecting these nonexistent/user roots.
        for path in ["/private/tmp", "/private/tmp-c1-synthetic-sibling", "/Users/c1-synthetic-not-accessed"] {
            #expect(throws: CapabilityProbeFailure.unsafeRoot) {
                try CapabilityProbe.prepare(root: URL(fileURLWithPath: path, isDirectory: true))
            }
        }
    }
    @Test func symlinkRootCannotAliasAnAllowedDirectory() throws {
        let container = try boundaryContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let target = container.appendingPathComponent("target", isDirectory: true)
        let alias = container.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        #expect(throws: CapabilityProbeFailure.unsafeRoot) { try CapabilityProbe.prepare(root: alias) }
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("c1-probe-root").path))
    }
    @Test func markerSymlinkIsRejectedWithoutChangingSyntheticTarget() throws {
        let container = try boundaryContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("root", isDirectory: true)
        let target = container.appendingPathComponent("synthetic-target")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let sentinel = Data("synthetic-marker-sentinel".utf8)
        try sentinel.write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("c1-probe-root"), withDestinationURL: target)
        #expect(throws: CapabilityProbeFailure.unsafeRoot) { try CapabilityProbe.prepare(root: root) }
        #expect(try Data(contentsOf: target) == sentinel)
    }
}
