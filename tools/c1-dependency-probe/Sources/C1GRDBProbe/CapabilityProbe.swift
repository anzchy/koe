import Foundation
import GRDB

public enum CapabilityProbeFailure: String, Error, Sendable {
    case unsafeRoot, rootNotEmpty, markerMissing, databaseMissing, unexpectedValue, migrationMismatch
}
public struct CapabilityProbeValue: Equatable, Sendable {
    public let id: String
    public let digest: String
    public init(id: String, digest: String) { self.id = id; self.digest = digest }
}

/// Dependency capability sample only; not KoeStore or a product recording schema.
/// All operations are restricted to a newly allocated, marked system-temp root.
public enum CapabilityProbe {
    public static let synthetic = CapabilityProbeValue(id: "synthetic-probe-001", digest: String(repeating: "a", count: 64))
    private static let marker = Data("c1-grdb-synthetic-root-v1\n".utf8)
    private static let files: Set<String> = ["c1-probe-root", "probe.sqlite", "probe.sqlite-wal", "probe.sqlite-shm",
                                           "backup.sqlite", "backup.sqlite-wal", "backup.sqlite-shm"]
    private static func root(_ url: URL, marked: Bool) throws -> URL {
        guard url.isFileURL, !url.pathComponents.contains("..") else { throw CapabilityProbeFailure.unsafeRoot }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let declared = url.standardizedFileURL
        // System /tmp aliases are accepted only when the whole declared root
        // equals its resolved path. Callers supply physical temp URLs.
        guard declared.path == resolved.path else { throw CapabilityProbeFailure.unsafeRoot }
        // Compare both sides in the same Foundation canonical namespace. On
        // macOS /private/tmp may standardize to /tmp; comparing against the raw
        // allowlist spelling rejects the CLI's own isolated temp directory.
        let allowed = [FileManager.default.temporaryDirectory,
                       URL(fileURLWithPath: "/private/tmp", isDirectory: true)]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL }
        guard allowed.contains(where: { resolved.path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }) else {
            throw CapabilityProbeFailure.unsafeRoot
        }
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CapabilityProbeFailure.unsafeRoot
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: resolved.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw CapabilityProbeFailure.unsafeRoot }
        let children = try FileManager.default.contentsOfDirectory(at: resolved, includingPropertiesForKeys: [.isSymbolicLinkKey])
        for child in children {
            guard files.contains(child.lastPathComponent), try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CapabilityProbeFailure.unsafeRoot
            }
        }
        if marked {
            guard try Data(contentsOf: resolved.appendingPathComponent("c1-probe-root")) == marker else {
                throw CapabilityProbeFailure.markerMissing
            }
        } else if !children.isEmpty { throw CapabilityProbeFailure.rootNotEmpty }
        return resolved
    }
    public static func prepare(root url: URL) throws {
        let folder = try root(url, marked: false)
        try marker.write(to: folder.appendingPathComponent("c1-probe-root"), options: .withoutOverwriting)
    }
    private static func database(root url: URL, name: String = "probe.sqlite", existing: Bool = true) throws -> DatabaseQueue {
        let folder = try root(url, marked: true), file = folder.appendingPathComponent(name)
        if existing && !FileManager.default.fileExists(atPath: file.path) { throw CapabilityProbeFailure.databaseMissing }
        return try DatabaseQueue(path: file.path)
    }
    private static func migrator(includeAnnotation: Bool) -> DatabaseMigrator {
        var migrations = DatabaseMigrator()
        migrations.registerMigration("probe-create") { db in
            try db.create(table: "dependency_probe") { table in
                table.column("probe_id", .text).primaryKey()
                table.column("digest", .text).notNull()
            }
        }
        if includeAnnotation {
            // A dependency-API fixture, not a proposed KoeStore business v2.
            migrations.registerMigration("probe-add-annotation") { db in
                try db.alter(table: "dependency_probe") { table in table.add(column: "annotation", .text) }
            }
        }
        return migrations
    }
    public static func seed(root: URL) throws {
        let queue = try database(root: root, existing: false)
        defer { try? queue.close() }
        try migrator(includeAnnotation: false).migrate(queue)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO dependency_probe (probe_id,digest) VALUES (?,?)", arguments: [synthetic.id, synthetic.digest])
        }
        try queue.close()
    }
    public static func read(root: URL, backup: Bool = false) throws -> CapabilityProbeValue {
        let queue = try database(root: root, name: backup ? "backup.sqlite" : "probe.sqlite")
        defer { try? queue.close() }
        let value = try queue.read { db in
            guard let id = try String.fetchOne(db, sql: "SELECT probe_id FROM dependency_probe"),
                  let digest = try String.fetchOne(db, sql: "SELECT digest FROM dependency_probe"),
                  try Int.fetchOne(db, sql: "SELECT count(*) FROM dependency_probe") == 1 else {
                throw CapabilityProbeFailure.unexpectedValue
            }
            return CapabilityProbeValue(id: id, digest: digest)
        }
        try queue.close()
        return value
    }
    public static func verify(root: URL, expected: CapabilityProbeValue = synthetic, backup: Bool = false) throws {
        guard try read(root: root, backup: backup) == expected else { throw CapabilityProbeFailure.unexpectedValue }
    }
    public static func backup(root: URL) throws {
        let source = try database(root: root)
        defer { try? source.close() }
        let destination = try database(root: root, name: "backup.sqlite", existing: false)
        defer { try? destination.close() }
        // GRDB's actual SQLite online backup API, not FileManager.copyItem.
        try source.backup(to: destination)
        try destination.close(); try source.close()
        try verify(root: root, backup: true)
    }
    public static func migrate(root: URL) throws {
        let queue = try database(root: root)
        defer { try? queue.close() }
        let migrations = migrator(includeAnnotation: true)
        try migrations.migrate(queue); try migrations.migrate(queue)
        try queue.write { db in
            try db.execute(sql: "UPDATE dependency_probe SET annotation=? WHERE probe_id=?", arguments: ["synthetic-migrated", synthetic.id])
        }
        let annotation = try queue.read { db in try String.fetchOne(db, sql: "SELECT annotation FROM dependency_probe") }
        guard annotation == "synthetic-migrated" else { throw CapabilityProbeFailure.migrationMismatch }
        try queue.close(); try verify(root: root)
    }
    public static func changeSyntheticDigest(root: URL) throws {
        let queue = try database(root: root)
        defer { try? queue.close() }
        try queue.write { db in try db.execute(sql: "UPDATE dependency_probe SET digest=?", arguments: [String(repeating: "b", count: 64)]) }
    }
}
