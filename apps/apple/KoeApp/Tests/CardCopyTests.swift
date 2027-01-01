import Foundation
import KoeProtocol
import KoeSession
import Testing
@testable import KoeAppCore

/// Download states from a real library in an isolated folder.
@Suite struct CardCopyTests {
    private let card = IdentityEvidence.verifiedSerial("SYNTHETIC-APP") // as in SyntheticRecording
    private func entry(_ name: String, time: String = "20260101080000") -> RecordingEntry {
        .synthetic(name, time: time, bytes: UInt64(SyntheticRecording.bytes.count))
    }

    @Test func eachStateIsFoundInTheRegisteredLibrary() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place), library = try await access.library()
        _ = try await SyntheticRecording.register(in: library, name: "kept")
        // Both stored time formats are the same recording.
        _ = try await SyntheticRecording.register(in: library, name: "dashed", time: "2026-01-01 08:00:00")
        let lost = try await SyntheticRecording.register(in: library, name: "lost")
        let changed = try await SyntheticRecording.register(in: library, name: "changed")
        try FileManager.default.removeItem(at: lost.file)
        try (SyntheticRecording.bytes + Data([0])).write(to: changed.file)
        try await SyntheticDownload.leaveUnsettled(in: library, name: "unsettled", time: "20260101080000")
        let names = ["kept", "dashed", "lost", "changed", "unsettled", "new"]
        let found = try await access.copies(of: names.map { entry($0) }, from: card)
        let states = names.map { found[entry($0)] }
        #expect(states == [.inLibrary, .inLibrary, .fileMissing, .needsCheck, .unsettled, .notDownloaded])
        await access.close()
    }

    @Test func matchNeedsTheSameCardTimeAndSize() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place)
        _ = try await SyntheticRecording.register(in: access.library(), name: "one")
        #expect(try await access.copies(of: [entry("one")], from: card) == [entry("one"): .inLibrary])
        #expect(try await access.copies(of: [entry("one")], from: .verifiedSerial("SYNTHETIC-OTHER")) == [entry("one"): .notDownloaded])
        let later = entry("one", time: "20260101080001"), larger = RecordingEntry.synthetic("one", bytes: 999)
        #expect(try await access.copies(of: [later, larger], from: card) == [later: .notDownloaded, larger: .notDownloaded])
        await access.close()
    }

    // Reading every copy would take minutes for a full library.
    @Test func audioIsNotOpened() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place)
        let added = try await SyntheticRecording.register(in: access.library(), name: "one")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: added.file.path)
        #expect(throws: (any Error).self) { try Data(contentsOf: added.file) } // control
        #expect(try await access.copies(of: [entry("one")], from: card) == [entry("one"): .inLibrary])
        await access.close()
    }

    @Test func unavailableLibraryIsAProblemNotAnEmptyAnswer() async throws {
        let folder = try TestFolder(), first = LibraryAccess(place: folder.place)
        _ = try await first.library()
        await first.close()
        try FileManager.default.moveItem(at: folder.place.directory, to: folder.url.appending(path: "moved"))
        let access = LibraryAccess(place: folder.place)
        await #expect(throws: LibraryProblem.missing) { try await access.copies(of: [entry("one")], from: card) }
        await access.close()
    }

    @Test func thousandRecordingsWithMeasuredTime() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place), library = try await access.library()
        for number in 0..<500 { _ = try await SyntheticRecording.register(in: library, name: "synthetic-\(number)") }
        let entries = (0..<1_000).map { entry("synthetic-\($0)") }
        let clock = ContinuousClock(), started = clock.now
        let found = try await access.copies(of: entries, from: card)
        print("TASK68_MEASURED entries=\(found.count) registered=500 elapsed=\(started.duration(to: clock.now))")
        #expect(found.values.filter { $0 == .inLibrary }.count == 500)
        #expect(found.values.filter { $0 == .notDownloaded }.count == 500)
        await access.close()
    }
}
