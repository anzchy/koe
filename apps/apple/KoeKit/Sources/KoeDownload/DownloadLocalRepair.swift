import Foundation
import Darwin

// Which managed temporary files a live reception in THIS process still owns. The
// library's exclusive writer lock already excludes other processes, and a killed
// process leaves no entry. Presence only ever blocks a cleanup, never allows one.
package enum DownloadLiveTemporaries {
    private struct Identity: Equatable { let device: UInt64; let inode: UInt64 }
    private static let state = Table()
    private final class Table: @unchecked Sendable {
        let lock = NSLock()
        var owners: [UUID: Identity] = [:]
    }
    static func register(_ owner: UUID, descriptor: Int32) {
        var value = stat(); guard fstat(descriptor, &value) == 0 else { return }
        state.lock.lock(); defer { state.lock.unlock() }
        state.owners[owner] = .init(device: UInt64(truncatingIfNeeded: value.st_dev), inode: UInt64(value.st_ino))
    }
    static func release(_ owner: UUID) { state.lock.lock(); state.owners[owner] = nil; state.lock.unlock() }
    package static func owns(_ object: ManagedNamedObject) -> Bool {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.owners.values.contains(.init(device: object.device, inode: object.inode))
    }
}
package struct ManagedNamedObject: Equatable, Sendable {
    package let device: UInt64
    package let inode: UInt64
    package let linkCount: UInt64
}

// Package-only primitives for KoeStore's receipt-proven repair. They carry no
// policy: KoeStore must already have proven registration and formal-file health.
extension ManagedPublicationDirectory {
    // nil means the name is really absent; anything irregular throws.
    package func namedObject(_ name: String) throws -> ManagedNamedObject? {
        try validateNow()
        var value = stat()
        if lstat(root.appendingPathComponent(name).path, &value) != 0 {
            guard errno == ENOENT else { throw DownloadIssue.storageFailure }
            return nil
        }
        let object = try object(name)
        return .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino), linkCount: UInt64(object.st_nlink))
    }
    package func entryNames() throws -> [String] {
        try validateNow()
        do { return try FileManager.default.contentsOfDirectory(atPath: root.path) } catch { throw DownloadIssue.storageFailure }
    }
    package func synchronizeEntries() throws { try synchronize() }
    // Removes one `.partial-` name of exactly `expected`. With `sharing`, that
    // formal name must be the only other link of the same object; without it the
    // temporary must be a single-link file of its own.
    package func removeRedundantTemporary(_ name: String, expected: ManagedNamedObject, sharing formal: String?) throws {
        guard name.hasPrefix(".partial-"), try namedObject(name) == expected, !DownloadLiveTemporaries.owns(expected),
              expected.linkCount == (formal == nil ? 1 : 2) else { throw DownloadIssue.storageFailure }
        if let formal { guard formal != name, try namedObject(formal) == expected else { throw DownloadIssue.storageFailure } }
        try unlinkOwned(name, expectedDevice: expected.device, inode: expected.inode)
    }
}
