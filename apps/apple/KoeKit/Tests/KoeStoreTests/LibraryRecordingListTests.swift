#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeStore

// Uses only KoeStore's public interface, as the App will.
@Suite(.storeExecutor) struct LibraryRecordingListTests {
    private func copy(of f: C1Fixture, name: String, time: String, title: String?) throws -> CompleteCopyRegistration {
        let id = CopyID()
        return CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-LIST", originalName: name,
                                    recordedTime: time, byteCount: UInt64(f.bytes.count)),
            copy: LibraryCopy(id: id, relativePath: try ManagedRelativePath("audio/" + id.rawValue.uuidString.lowercased() + ".ogg"),
                              byteCount: UInt64(f.bytes.count), sha256: f.registration.copy.sha256, evidence: .p1StrictOgg),
            title: title)
    }
    private func location(_ f: C1Fixture, _ registration: CompleteCopyRegistration) -> URL {
        f.root.location.appendingPathComponent(registration.copy.relativePath.value)
    }
    private func register(_ f: C1Fixture, _ library: KoeLibrary, _ registration: CompleteCopyRegistration) async throws {
        try f.bytes.write(to: location(f, registration), options: .withoutOverwriting)
        _ = try await library.registerCompleteCopy(registration)
    }

    @Test func emptyLibraryHasNoRecordings() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        #expect(try await library.recordings().isEmpty)
        await library.close()
        #expect(await c2Issue { _ = try await library.recordings() } == .closed)
    }

    @Test func registeredFactsAreListedNewestFirstAcrossBothStoredTimeFormats() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        let old = try copy(of: f, name: "oldest", time: "20260101000000", title: nil)
        let newest = try copy(of: f, name: "newest", time: "2026-03-01 08:00:00", title: "synthetic-newest")
        let middle = try copy(of: f, name: "middle", time: "20260201000000", title: "synthetic-middle")
        for value in [old, newest, middle] { try await register(f, library, value) }
        let size = UInt64(f.bytes.count)
        #expect(try await library.recordings() == [
            .init(id: newest.recordingID, title: "synthetic-newest", originalName: "newest", recordedTime: "2026-03-01 08:00:00", byteCount: size, fileState: .present),
            .init(id: middle.recordingID, title: "synthetic-middle", originalName: "middle", recordedTime: "20260201000000", byteCount: size, fileState: .present),
            .init(id: old.recordingID, title: nil, originalName: "oldest", recordedTime: "20260101000000", byteCount: size, fileState: .present)
        ])
        await library.close()
    }

    @Test func missingFileIsDistinctFromFileNeedingReview() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        let names = ["present", "missing", "resized", "linked", "aliased", "directory"]
        var values: [String: CompleteCopyRegistration] = [:]
        for name in names {
            let value = try copy(of: f, name: name, time: "20260101000000", title: nil)
            try await register(f, library, value); values[name] = value
        }
        let files = FileManager.default
        func path(_ name: String) throws -> URL { location(f, try #require(values[name])) }
        try files.removeItem(at: path("missing"))
        try (f.bytes + Data([0])).write(to: path("resized"))
        try files.removeItem(at: path("linked"))
        try files.createSymbolicLink(at: path("linked"), withDestinationURL: f.input)
        try files.linkItem(at: path("aliased"), to: f.root.location.appendingPathComponent("audio/synthetic-alias"))
        try files.removeItem(at: path("directory"))
        try files.createDirectory(at: path("directory"), withIntermediateDirectories: false)
        let listed = Dictionary(uniqueKeysWithValues: try await library.recordings().map { ($0.originalName, $0) })
        #expect(listed.mapValues(\.fileState) == ["present": .present, "missing": .missing, "resized": .pendingReview,
                                                  "linked": .pendingReview, "aliased": .pendingReview, "directory": .pendingReview])
        // The registered facts do not change because a file did.
        #expect(listed.values.allSatisfy { $0.byteCount == UInt64(f.bytes.count) })
        await library.close()
    }

    // After registration the file may keep its temporary name as a second hard link,
    // for a moment or until a local repair. Only the name in its receipt explains that.
    @Test func leftoverPublicationNameDoesNotMakeAGoodRecordingNeedReview() async throws {
        let fixture = try await PR46Fixture.make(), residue = try await repairResidue(fixture), files = FileManager.default
        func states() async throws -> [RecordingFileState] { try await fixture.library.recordings().map(\.fileState) }
        #expect(try repairFiles(fixture.audio) == .init(partials: 1, formals: 1, inodes: 1))
        #expect(try await states() == [.present])
        // A third name is not explained by the receipt.
        let other = fixture.audio.appendingPathComponent("synthetic-other-name")
        try files.linkItem(at: residue.formal, to: other)
        #expect(try await states() == [.pendingReview])
        // Two links again, but the receipt's name is gone: the second one is unknown.
        let away = fixture.parent.appendingPathComponent("moved-part")
        try files.removeItem(at: residue.part)
        #expect(try await states() == [.pendingReview])
        // The receipt's name exists, but it is a different file with the same bytes.
        try fixture.bytes.write(to: residue.part, options: .withoutOverwriting)
        #expect(try await states() == [.pendingReview])
        try files.moveItem(at: residue.part, to: away)
        try files.removeItem(at: other)
        #expect(try await states() == [.present])
        await fixture.cleanup()
    }

    // Written by nothing in this package; the list must not be more lenient than `recording(_:)`.
    @Test(arguments: ["UPDATE recording_sources SET byte_count=134217729; UPDATE local_copies SET byte_count=134217729",
                      "UPDATE local_copies SET relative_path='audio/../synthetic.ogg'"])
    func rowsThatASingleLookupRefusesAreNotListed(change: String) async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        let value = try copy(of: f, name: "altered", time: "20260101000000", title: nil)
        try await register(f, library, value)
        try c4Database(f.root) { try $0.execute(sql: change) }
        let single = await c2Issue { _ = try await library.recording(value.recordingID) }
        #expect(single != nil)
        #expect(await c2Issue { _ = try await library.recordings() } == single)
        await library.close()
    }

    @Test func listingNeverOpensAudioFiles() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        let value = try copy(of: f, name: "unreadable", time: "20260101000000", title: nil)
        try await register(f, library, value)
        let path = location(f, value).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        // Control: opening this file fails, so only a metadata check can pass.
        #expect(throws: (any Error).self) { try Data(contentsOf: location(f, value)) }
        #expect(try await library.recordings().map(\.fileState) == [.present])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        await library.close()
    }

    @Test func repeatedRegistrationIsOneRecordingUsingTheLatestCopyAndCurrentTitle() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        let first = try copy(of: f, name: "same", time: "20260101000000", title: "synthetic-before")
        try await register(f, library, first)
        let next = CopyID()
        let second = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: first.recordingID,
            source: first.source, copy: LibraryCopy(id: next,
                relativePath: try ManagedRelativePath("audio/" + next.rawValue.uuidString.lowercased() + ".ogg"),
                byteCount: first.copy.byteCount, sha256: first.copy.sha256, evidence: .p1StrictOgg))
        try await register(f, library, second)
        _ = try await library.setTitle("synthetic-after", for: first.recordingID)
        try FileManager.default.removeItem(at: location(f, first))
        var listed = try await library.recordings()
        #expect(listed.map(\.id) == [first.recordingID])
        #expect(listed.first?.title == "synthetic-after")
        #expect(listed.first?.fileState == .present)
        try FileManager.default.removeItem(at: location(f, second))
        listed = try await library.recordings()
        #expect(listed.map(\.fileState) == [.missing])
        await library.close()
    }

    @Test func listingChangesNothingAndExcludesUnregisteredDownloads() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root))
        let value = try copy(of: f, name: "only", time: "20260101000000", title: nil)
        try await register(f, library, value)
        try f.bytes.write(to: f.root.location.appendingPathComponent("audio/.partial-synthetic"), options: .withoutOverwriting)
        let before = try c4Files(f.root, includingModificationDates: true)
        #expect(try await library.recordings().map(\.id) == [value.recordingID])
        #expect(try await library.recordings().map(\.id) == [value.recordingID])
        #expect(try c4Files(f.root, includingModificationDates: true) == before)
        await library.close()
    }

    @Test func oneThousandRecordingsFromRealSQLiteAreListedWithMeasuredTime() async throws {
        let f = try C1Fixture(), library = try await KoeLibrary.open(.createNew(f.root)), count = 1_000
        let audio = f.root.location.appendingPathComponent("audio")
        try c4Database(f.root) { db in
            for index in 0..<count {
                let recording = UUID().uuidString.lowercased(), source = UUID().uuidString.lowercased()
                let copy = UUID().uuidString.lowercased(), path = "audio/\(copy).ogg"
                let time = String(format: "20260101%02d%02d%02d", index / 3600, index / 60 % 60, index % 60)
                try db.execute(sql: "INSERT INTO logical_recordings VALUES(?,?)", arguments: [recording, "synthetic-\(index)"])
                try db.execute(sql: "INSERT INTO recording_sources VALUES(?,?,?,?,?,?)",
                               arguments: [source, recording, "SYNTHETIC-LIST", "entry-\(index)", time, f.bytes.count])
                try db.execute(sql: "INSERT INTO local_copies VALUES(?,?,?,?,?,?,'p1StrictOgg')",
                               arguments: [copy, recording, source, path, f.bytes.count, f.registration.copy.sha256])
                try db.execute(sql: "INSERT INTO registration_operations VALUES(?,?,?,?,?,?)",
                               arguments: [UUID().uuidString.lowercased(), UUID().uuidString.lowercased(), recording, source, copy, Data("{}".utf8)])
                // Every tenth file is missing and the one after it has another size.
                if index % 10 != 0 {
                    try (index % 10 == 1 ? f.bytes + Data([0]) : f.bytes).write(to: audio.appendingPathComponent("\(copy).ogg"))
                }
            }
        }
        let clock = ContinuousClock(), started = clock.now
        let listed = try await library.recordings()
        let elapsed = started.duration(to: clock.now)
        print("TASK78_MEASURED recordings=\(listed.count) elapsed=\(elapsed)")
        #expect(listed.map(\.originalName) == (0..<count).reversed().map { "entry-\($0)" })
        #expect(listed.filter { $0.fileState == .missing }.count == 100)
        #expect(listed.filter { $0.fileState == .pendingReview }.count == 100)
        #expect(listed.filter { $0.fileState == .present }.count == 800)
        await library.close()
    }
}
#endif
