import Foundation
import Testing
@testable import C1GRDBProbe

private func freshRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("c1-grdb-synthetic-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return root
}
@Suite struct GRDBCapabilityTests {
    @Test func realSQLiteWriteCloseReadAndWrongValueNegativeControl() throws {
        let root = try freshRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try CapabilityProbe.prepare(root: root); try CapabilityProbe.seed(root: root)
        try CapabilityProbe.verify(root: root)
        #expect(throws: CapabilityProbeFailure.unexpectedValue) {
            try CapabilityProbe.verify(root: root, expected: .init(id: "synthetic-wrong-id", digest: CapabilityProbe.synthetic.digest))
        }
    }
    @Test func actualBackupRetainsSnapshotWhenSourceChanges() throws {
        let root = try freshRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try CapabilityProbe.prepare(root: root); try CapabilityProbe.seed(root: root)
        try CapabilityProbe.backup(root: root); try CapabilityProbe.changeSyntheticDigest(root: root)
        try CapabilityProbe.verify(root: root, backup: true)
        #expect(throws: CapabilityProbeFailure.unexpectedValue) { try CapabilityProbe.verify(root: root) }
    }
    @Test func actualMigrationPreservesRowAndRepeatsIdempotently() throws {
        let root = try freshRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try CapabilityProbe.prepare(root: root); try CapabilityProbe.seed(root: root)
        try CapabilityProbe.migrate(root: root); try CapabilityProbe.migrate(root: root)
        try CapabilityProbe.verify(root: root)
    }
    @Test func missingDatabaseCannotSilentlyCreateReadResult() throws {
        let root = try freshRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try CapabilityProbe.prepare(root: root)
        #expect(throws: CapabilityProbeFailure.databaseMissing) { try CapabilityProbe.verify(root: root) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("probe.sqlite").path))
    }
}
