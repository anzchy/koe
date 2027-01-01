import Darwin
import Foundation
import KoeStore

/// Where the library is kept and where its location is remembered.
public struct LibraryPlace: Sendable {
    /// Where the first library is made. Later starts use the saved location.
    let directory: URL
    let recordFile: URL
    /// Tests make saving fail here. Never set by the app.
    var beforeSaving: (@Sendable (LibraryRecord) throws -> Void)?
    /// Tests hold `LibraryAccess` between two steps here. Never set by the app.
    var duringStep: (@Sendable (LibraryStep) async -> Void)?

    public init(directory: URL, recordFile: URL) {
        self.directory = directory
        self.recordFile = recordFile
    }

    /// The user's own library.
    public static var standard: LibraryPlace {
        let folder = URL.applicationSupportDirectory.appending(path: "koe")
        return LibraryPlace(directory: folder.appending(path: "library"), recordFile: folder.appending(path: "library-location.json"))
    }

    var record: LibraryRecordFile { LibraryRecordFile(url: recordFile, beforeSaving: beforeSaving) }
}

/// `opened`: a library was opened and no caller has it yet.
/// `closed`: a failed library was closed and is checked next.
/// `waiting`: another call waits until that opening or check is over.
enum LibraryStep: Sendable { case opened, closed, waiting }

/// The remembered location and identity. It is saved before the library is made
/// and confirmed afterwards, so an interrupted first start can be told apart
/// from a library that has gone missing.
struct LibraryRecord: Codable, Sendable {
    var version = 1
    var root: ManagedLibraryRoot
    var isCreated: Bool
}

struct LibraryRecordFile: Sendable {
    let url: URL
    var beforeSaving: (@Sendable (LibraryRecord) throws -> Void)?

    /// `nil` only when nothing is there. Any other failure is `placeUnknown`, never
    /// a first start. A link to a missing file is something, so links are not followed.
    func read() throws -> LibraryRecord? {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return nil }
        do {
            let record = try JSONDecoder().decode(LibraryRecord.self, from: Data(contentsOf: url))
            guard record.version == 1 else { throw LibraryProblem.placeUnknown }
            return record
        } catch {
            throw LibraryProblem.placeUnknown
        }
    }

    /// Complete or not at all. Without `replacing`, an existing file is kept and
    /// the call fails: another copy of the app started first.
    func save(_ record: LibraryRecord, replacing: Bool) throws {
        do {
            try beforeSaving?(record)
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let part = folder.appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: part) } // already renamed on success
            try JSONEncoder().encode(record).write(to: part, options: .withoutOverwriting)
            try synchronize(part)
            guard renamex_np(part.path, url.path, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? LibraryProblem.inUse : LibraryProblem.noAccess
            }
            try synchronize(folder)
        } catch {
            throw error as? LibraryProblem ?? .noAccess
        }
    }

    private func synchronize(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw LibraryProblem.noAccess }
        defer { Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw LibraryProblem.noAccess }
    }
}
