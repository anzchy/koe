#if os(macOS)
import Foundation
import Darwin
import GRDB
import KoeStore
import KoeDownload

// Fault injection and independent SQL inspection touch only a fixture's real
// SQLite file. Installation always goes through public TaskJournalStore.prepare.
func c4Database<Value>(_ root: ManagedLibraryRoot, _ body: (Database) throws -> Value) throws -> Value {
    let queue = try DatabaseQueue(path: LibraryLayout(root: root).databaseLocation.path)
    defer { try? queue.close() }
    return try queue.write(body)
}

func c4Count(_ root: ManagedLibraryRoot, _ sql: String) throws -> Int {
    try c4Database(root) { try Int.fetchOne($0, sql: sql) ?? -1 }
}

// Include the database, identity, lock and every audio/part name and byte. A
// query must not publish, remove, replace, register or change recovered/state.
struct C4FileSnapshot: Equatable {
    let bytes: Data
    let inode: UInt64
    let links: UInt64
    let permissions: UInt64
    let modified: Date?
}

func c4Files(_ root: ManagedLibraryRoot, includingModificationDates: Bool = false) throws -> [String: C4FileSnapshot] {
    let base = root.location
    let paths = try FileManager.default.subpathsOfDirectory(atPath: base.path).sorted()
    var result: [String: C4FileSnapshot] = [:]
    for path in paths {
        let url = base.appendingPathComponent(path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if attributes[.type] as? FileAttributeType == .typeRegular {
            result[path] = C4FileSnapshot(bytes: try Data(contentsOf: url),
                inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                links: (attributes[.referenceCount] as? NSNumber)?.uint64Value ?? 0,
                permissions: (attributes[.posixPermissions] as? NSNumber)?.uint64Value ?? 0,
                modified: includingModificationDates ? attributes[.modificationDate] as? Date : nil)
        }
    }
    return result
}

func c4RetainedReceipt(_ fixture: C1Fixture, intent: DownloadRegistrationIntent) throws -> DownloadPublicationReceipt {
    let draft = try c2Receipt(fixture, intent: intent)
    let part = fixture.root.location.appendingPathComponent(draft.part.value)
    try fixture.bytes.write(to: part, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: part)
    try file.synchronize(); try file.close()
    var object = stat()
    guard lstat(part.path, &object) == 0 else { throw StoreIssue.storageUnavailable }
    return try c2Receipt(fixture, intent: intent, object: .init(
        device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)))
}

final class C4ReviewEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ManagedPublicationBoundary] = []
    func record(_ value: ManagedPublicationBoundary) { lock.lock(); defer { lock.unlock() }; values.append(value) }
    func snapshot() -> [ManagedPublicationBoundary] { lock.lock(); defer { lock.unlock() }; return values }
}
#endif
