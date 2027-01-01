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

    /// `nil` only when there is no file. Any other failure is `placeUnknown`, never a first start.
    func read() throws -> LibraryRecord? {
        do {
            let record = try JSONDecoder().decode(LibraryRecord.self, from: Data(contentsOf: url))
            guard record.version == 1 else { throw LibraryProblem.placeUnknown }
            return record
        } catch CocoaError.fileReadNoSuchFile {
            return nil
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
