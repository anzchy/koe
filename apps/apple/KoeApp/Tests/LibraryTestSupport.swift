import CryptoKit
import Foundation
import KoeDownload
import KoeStore
@testable import KoeAppCore

/// An isolated place for one test. Nothing here is the user's own library.
final class TestFolder: Sendable {
    let url: URL
    let place: LibraryPlace

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "koe-app-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        place = LibraryPlace(directory: url.appending(path: "support/library"),
                             recordFile: url.appending(path: "support/library-location.json"))
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place.directory.path)
        try? FileManager.default.removeItem(at: url)
    }

    var record: LibraryRecordFile { LibraryRecordFile(url: place.recordFile) }
    var database: URL { place.directory.appending(path: "state/library.sqlite") }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Every path under the folder, to show that a refused start changed nothing.
    func contents() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: url.path).sorted() }

    /// Changes the database's bytes and keeps the same file: a new file in its
    /// place would be reported as another library.
    func overwriteDatabase(_ bytes: Data, at offset: UInt64 = 0, keepingRest: Bool = false) throws {
        let file = try FileHandle(forWritingTo: database)
        defer { try? file.close() }
        if !keepingRest { try file.truncate(atOffset: offset) }
        try file.seek(toOffset: offset)
        try file.write(contentsOf: bytes)
    }

    func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
}

/// Registers synthetic recordings through the same public call a download uses.
enum SyntheticRecording {
    /// One valid Ogg page around plain text: accepted by the library, not playable.
    static let bytes = page("KOE-APP-SYNTHETIC-CONTAINER!")

    /// Other text makes another file, so that two recordings do not have the same content.
    static func page(_ text: String) -> Data {
        let payload = Array(text.utf8)
        var page = [UInt8](repeating: 0, count: 27)
        page.replaceSubrange(0..<4, with: Array("OggS".utf8))
        page[5] = 6 // first and last page
        page[14] = 1 // stream number
        page[26] = 1 // one segment
        page.append(UInt8(payload.count))
        page += payload
        let checksum = DownloadOgg.pageChecksum(page)
        for index in 0..<4 { page[22 + index] = UInt8(truncatingIfNeeded: checksum >> (index * 8)) }
        return Data(page)
    }

    static let digest: String = hash(of: bytes)
    static func hash(of data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func register(in library: KoeLibrary, name: String = "synthetic", time: String = "20260101080000",
                         title: String? = nil, serial: String = "SYNTHETIC-APP",
                         bytes: Data = SyntheticRecording.bytes) async throws -> (id: Recording.ID, file: URL) {
        let copy = CopyID(), recording = RecordingID()
        let path = try ManagedRelativePath("audio/" + copy.rawValue.uuidString.lowercased() + ".ogg")
        let file = await library.root.location.appending(path: path.value)
        try bytes.write(to: file, options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(CompleteCopyRegistration(
            operationID: OperationID(), attemptID: AttemptID(), recordingID: recording,
            source: RecordingSource(id: SourceID(), verifiedSerial: serial, originalName: name,
                                    recordedTime: time, byteCount: UInt64(bytes.count)),
            copy: LibraryCopy(id: copy, relativePath: path, byteCount: UInt64(bytes.count), sha256: hash(of: bytes), evidence: .p1StrictOgg),
            title: title))
        return (recording.rawValue.uuidString, file)
    }
}

/// A library whose answers and timing the test decides.
actor StubLibrary: LibrarySource {
    private var shown: [Recording]
    private var problem: LibraryProblem?
    private var refusesTitles = false
    private var failsAfterStoringTitles = false
    private var holdsNext = false
    private var held: CheckedContinuation<Void, Never>?
    private(set) var writes = 0
    private(set) var isClosed = false

    init(_ recordings: [Recording] = [], problem: LibraryProblem? = nil) { shown = recordings; self.problem = problem }

    func answer(_ recordings: [Recording] = [], problem: LibraryProblem? = nil) { shown = recordings; self.problem = problem }
    func refuseTitles() { refusesTitles = true }
    func failAfterStoringTitles() { failsAfterStoringTitles = true }
    func holdNextRead() { holdsNext = true }
    var isHolding: Bool { held != nil }
    func release() { held?.resume(); held = nil }

    func recordings() async throws -> [Recording] {
        let found = shown, failure = problem
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { held = $0 }
        }
        if let failure { throw failure }
        return found
    }
    func setTitle(_ title: String?, for id: Recording.ID) async throws {
        writes += 1
        if refusesTitles { throw LibraryProblem.noAccess }
        if let index = shown.firstIndex(where: { $0.id == id }) { shown[index].title = title }
        if failsAfterStoringTitles { throw LibraryProblem.noAccess }
    }
    func revealTarget(for id: Recording.ID) async throws -> RevealTarget? {
        if let problem { throw problem }
        return shown.contains { $0.id == id } ? .file(URL(filePath: "/synthetic/\(id)")) : nil
    }
    func folder() async -> URL? { URL(filePath: "/synthetic") }
    func close() async { isClosed = true }
}

extension Recording {
    static func synthetic(_ id: String, title: String? = nil, time: String? = "20260101080000", file: File = .present) -> Recording {
        Recording(id: id, title: title, recordedAt: time.flatMap(CardTime.date), seconds: nil, byteCount: 1_000, file: file)
    }
}
