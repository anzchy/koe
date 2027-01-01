import Foundation
import KoeStore
import os
import Testing
@testable import KoeAppCore

/// Opening rules, checked with real libraries in an isolated folder.
@Suite struct LibraryAccessTests {
    private func problem(_ access: LibraryAccess) async -> LibraryProblem? {
        do { _ = try await access.recordings(); return nil }
        catch { return error as? LibraryProblem }
    }
    private func libraryID(_ access: LibraryAccess) async throws -> LibraryID { try await access.library().root.libraryID }

    /// Makes a library with one recording, as after an earlier run of the app.
    private func initialize(_ folder: TestFolder, title: String? = nil) async throws -> (library: LibraryID, recording: Recording.ID, file: URL) {
        let access = LibraryAccess(place: folder.place)
        let added = try await SyntheticRecording.register(in: access.library(), title: title)
        let id = try await libraryID(access)
        await access.close()
        return (id, added.id, added.file)
    }

    // MARK: First start

    @Test func firstStartCreatesOneLibraryAndOpensTheSameOneLater() async throws {
        let folder = try TestFolder(), first = LibraryAccess(place: folder.place)
        #expect(try folder.contents().isEmpty) // making the object touches nothing
        #expect(try await first.recordings().isEmpty)
        let id = try await libraryID(first)
        await first.close()
        let saved = try #require(try folder.record.read())
        #expect(saved.isCreated && saved.root.libraryID == id)
        let second = LibraryAccess(place: folder.place)
        #expect(try await libraryID(second) == id)
        await second.close()
    }

    @Test func simultaneousCallersShareOneOpenLibrary() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place)
        let found = try await withThrowingTaskGroup(of: ObjectIdentifier.self) { group in
            for _ in 0..<20 { group.addTask { try await ObjectIdentifier(access.library()) } }
            return try await group.reduce(into: Set<ObjectIdentifier>()) { $0.insert($1) }
        }
        #expect(found.count == 1)
        await access.close()
    }

    @MainActor @Test func filesAreNeverTouchedOnTheMainThread() async throws {
        let folder = try TestFolder(), threads = OSAllocatedUnfairLock(initialState: [Bool]())
        var place = folder.place
        place.beforeSaving = { _ in threads.withLock { $0.append(Thread.isMainThread) } }
        let access = LibraryAccess(place: place)
        _ = try await access.recordings()
        #expect(threads.withLock { $0 } == [false, false])
        await access.close()
    }

    // MARK: Interrupted first start

    @Test func nothingIsCreatedWhenTheLocationCannotBeSaved() async throws {
        let folder = try TestFolder()
        var place = folder.place
        place.beforeSaving = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        #expect(await problem(LibraryAccess(place: place)) == .noAccess)
        #expect(try folder.contents().isEmpty)
    }

    // The library was made, but the note that says so was not written.
    @Test func libraryCreatedWithoutConfirmationIsOpenedAgainNotReplaced() async throws {
        let folder = try TestFolder()
        var place = folder.place
        place.beforeSaving = { if $0.isCreated { throw CocoaError(.fileWriteOutOfSpace) } }
        #expect(await problem(LibraryAccess(place: place)) == .noAccess)
        let planned = try #require(try folder.record.read())
        #expect(!planned.isCreated && folder.exists(folder.database))

        let restarted = LibraryAccess(place: folder.place)
        #expect(try await libraryID(restarted) == planned.root.libraryID)
        #expect(try folder.record.read()?.isCreated == true)
        await restarted.close()
    }

    @Test func startStoppedBeforeCreationContinuesWithTheSavedIdentity() async throws {
        let folder = try TestFolder(), id = LibraryID()
        let root = try ManagedLibraryRoot(location: folder.place.directory, libraryID: id)
        try folder.record.save(LibraryRecord(root: root, isCreated: false), replacing: false)
        let access = LibraryAccess(place: folder.place)
        #expect(try await libraryID(access) == id)
        await access.close()
    }

    @Test func halfMadeLibraryIsReportedAndLeftAlone() async throws {
        let folder = try TestFolder()
        let root = try ManagedLibraryRoot(location: folder.place.directory, libraryID: LibraryID())
        try folder.record.save(LibraryRecord(root: root, isCreated: false), replacing: false)
        try FileManager.default.createDirectory(at: folder.place.directory.appending(path: "state"), withIntermediateDirectories: true)
        let before = try folder.contents(), access = LibraryAccess(place: folder.place)
        #expect(await problem(access) == .unfinishedCreation)
        #expect(try folder.contents() == before)
        // Following the advice on the page works without a restart.
        try FileManager.default.moveItem(at: folder.place.directory, to: folder.url.appending(path: "moved"))
        #expect(await problem(access) == nil)
        await access.close()
    }

    // MARK: After the first start, only the original library is opened

    @Test func missingLibraryIsNeverReplacedByAnEmptyOne() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let away = folder.url.appending(path: "away")
        try FileManager.default.moveItem(at: folder.place.directory, to: away)
        let access = LibraryAccess(place: folder.place)
        #expect(await problem(access) == .missing)
        #expect(!folder.exists(folder.place.directory))
        try FileManager.default.moveItem(at: away, to: folder.place.directory)
        #expect(try await access.recordings().map(\.id) == [made.recording])
        #expect(try await libraryID(access) == made.library)
        await access.close()
    }

    @Test func libraryWithoutASavedLocationIsNotTakenForAFirstStart() async throws {
        let folder = try TestFolder()
        _ = try await initialize(folder)
        try FileManager.default.removeItem(at: folder.place.recordFile)
        let before = try folder.contents()
        #expect(await problem(LibraryAccess(place: folder.place)) == .placeUnknown)
        #expect(try folder.contents() == before)
    }

    @Test(arguments: ["", "not json", #"{"version":1}"#])
    func unreadableLocationIsNotTakenForAFirstStart(text: String) async throws {
        let folder = try TestFolder()
        try folder.write(text, to: folder.place.recordFile)
        #expect(await problem(LibraryAccess(place: folder.place)) == .placeUnknown)
        #expect(!folder.exists(folder.place.directory))
        #expect(try Data(contentsOf: folder.place.recordFile) == Data(text.utf8))
    }

    @Test func locationSavedByANewerAppIsNotGuessed() async throws {
        let folder = try TestFolder()
        let root = try ManagedLibraryRoot(location: folder.place.directory, libraryID: LibraryID())
        try folder.record.save(LibraryRecord(version: 2, root: root, isCreated: true), replacing: false)
        #expect(await problem(LibraryAccess(place: folder.place)) == .placeUnknown)
        #expect(!folder.exists(folder.place.directory))
    }

    @Test func locationThatCannotBeReadIsNotTakenForAFirstStart() async throws {
        let folder = try TestFolder()
        try FileManager.default.createDirectory(at: folder.place.recordFile, withIntermediateDirectories: true)
        #expect(await problem(LibraryAccess(place: folder.place)) == .placeUnknown)
        #expect(!folder.exists(folder.place.directory))
    }

    @Test func aSavedLocationIsNeverOverwrittenByASecondFirstStart() throws {
        let folder = try TestFolder()
        let root = try ManagedLibraryRoot(location: folder.place.directory, libraryID: LibraryID())
        let first = LibraryRecord(root: root, isCreated: true)
        try folder.record.save(first, replacing: false)
        let other = try ManagedLibraryRoot(location: folder.place.directory, libraryID: LibraryID())
        #expect(throws: LibraryProblem.inUse) { try folder.record.save(LibraryRecord(root: other, isCreated: false), replacing: false) }
        #expect(try folder.record.read()?.root.libraryID == root.libraryID)
        #expect(try folder.contents() == ["support", "support/library-location.json"]) // no temporary file left
    }

    @Test func anotherLibraryAtTheSamePlaceIsRefused() async throws {
        let folder = try TestFolder(), other = try TestFolder()
        _ = try await initialize(folder)
        _ = try await initialize(other)
        try FileManager.default.moveItem(at: folder.place.directory, to: folder.url.appending(path: "original"))
        try FileManager.default.moveItem(at: other.place.directory, to: folder.place.directory)
        #expect(await problem(LibraryAccess(place: folder.place)) == .replaced)
    }

    @Test func damagedLibraryIsNotAnEmptyOne() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let garbage = Data(repeating: 0x5A, count: 8_192)
        try garbage.write(to: folder.database) // same file, other bytes
        #expect(await problem(LibraryAccess(place: folder.place)) == .damaged)
        #expect(try Data(contentsOf: folder.database) == garbage)
        #expect(folder.exists(made.file))
    }

    @Test func libraryOpenElsewhereIsReportedUntilItIsClosed() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let other = LibraryAccess(place: folder.place), access = LibraryAccess(place: folder.place)
        _ = try await other.library()
        #expect(await problem(access) == .inUse)
        await other.close()
        #expect(try await access.recordings().map(\.id) == [made.recording])
        await access.close()
    }

    @Test func folderWithoutPermissionIsReportedAndCanBeRetried() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let path = folder.place.directory.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let access = LibraryAccess(place: folder.place)
        #expect(await problem(access) == .noAccess)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        #expect(try await access.recordings().map(\.id) == [made.recording])
        await access.close()
    }

    @Test func folderRemovedWhileOpenIsReportedAndCanBeRetried() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let access = LibraryAccess(place: folder.place), away = folder.url.appending(path: "away")
        #expect(try await access.recordings().count == 1)
        try FileManager.default.moveItem(at: folder.place.directory, to: away)
        #expect(await problem(access) == .missing)
        #expect(!folder.exists(folder.place.directory))
        try FileManager.default.moveItem(at: away, to: folder.place.directory)
        #expect(try await access.recordings().map(\.id) == [made.recording])
        await access.close()
    }

    @Test func closingReleasesTheLibraryAndRefusesLaterUse() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place)
        _ = try await access.library()
        await access.close()
        #expect(await problem(access) != nil)
        let next = LibraryAccess(place: folder.place)
        #expect(await problem(next) == nil)
        await next.close()
    }

    // MARK: Recordings

    @Test func changedTitleSurvivesReopening() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        for title in ["合成标题", nil] as [String?] {
            let writer = LibraryAccess(place: folder.place)
            try await writer.setTitle(title, for: made.recording)
            await writer.close()
            let reader = LibraryAccess(place: folder.place)
            #expect(try await reader.recordings().map(\.title) == [title])
            await reader.close()
        }
    }

    @Test func titleOfAnUnknownRecordingLeavesTheLibraryOpen() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let access = LibraryAccess(place: folder.place), library = try await access.library()
        await #expect(throws: (any Error).self) { try await access.setTitle("合成标题", for: UUID().uuidString) }
        #expect(try await access.library() === library)
        #expect(try await access.recordings().map(\.id) == [made.recording])
        await access.close()
    }

    @Test func listedFactsAndFileStatesComeFromTheLibrary() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place), library = try await access.library()
        let present = try await SyntheticRecording.register(in: library, time: "20260103080000", title: "合成标题")
        let missing = try await SyntheticRecording.register(in: library, time: "2026-01-02 08:00:00")
        let changed = try await SyntheticRecording.register(in: library, time: "20260101080000")
        try FileManager.default.removeItem(at: missing.file)
        try (Data(contentsOf: changed.file) + Data([0])).write(to: changed.file)
        #expect(try await access.recordings() == [
            Recording(id: present.id, title: "合成标题", recordedAt: CardTime.date("20260103080000"), seconds: nil, byteCount: 56, file: .present),
            Recording(id: missing.id, title: nil, recordedAt: CardTime.date("20260102080000"), seconds: nil, byteCount: 56, file: .missing),
            Recording(id: changed.id, title: nil, recordedAt: CardTime.date("20260101080000"), seconds: nil, byteCount: 56, file: .needsReview)
        ])
        await access.close()
    }

    @Test func finderGetsTheFileOrTheFolderItBelongsIn() async throws {
        let folder = try TestFolder(), made = try await initialize(folder), access = LibraryAccess(place: folder.place)
        guard case .file(let file)? = try await access.revealTarget(for: made.recording) else { Issue.record("file expected"); return }
        #expect(file.path == made.file.path)
        try FileManager.default.removeItem(at: made.file)
        guard case .folder(let audio)? = try await access.revealTarget(for: made.recording) else { Issue.record("folder expected"); return }
        #expect(audio.path == made.file.deletingLastPathComponent().path)
        #expect(try await access.revealTarget(for: UUID().uuidString) == nil)
        await access.close()
    }

    @Test func repairPageNamesTheOriginalFolder() async throws {
        let folder = try TestFolder()
        _ = try await initialize(folder)
        // Another default must not hide where the library really was.
        let moved = LibraryPlace(directory: folder.url.appending(path: "elsewhere"), recordFile: folder.place.recordFile)
        #expect(await LibraryAccess(place: moved).folder()?.path == folder.place.directory.path)
    }

    // Registration runs the real download path's checks, so preparing takes
    // longer than the two measured reads.
    @Test func oneThousandRecordingsAreReadWithinOneSecond() async throws {
        let folder = try TestFolder(), count = 1_000
        let writer = LibraryAccess(place: folder.place), library = try await writer.library()
        for index in 0..<count {
            let time = String(format: "20260101%02d%02d%02d", index / 3600, index / 60 % 60, index % 60)
            let added = try await SyntheticRecording.register(in: library, name: "entry-\(index)", time: time, title: "\(index)")
            if index % 10 == 0 { try FileManager.default.removeItem(at: added.file) }
        }
        await writer.close()

        let clock = ContinuousClock(), access = LibraryAccess(place: folder.place)
        var listed: [Recording] = []
        let cold = try await clock.measure { listed = try await access.recordings() }
        let again = try await clock.measure { _ = try await access.recordings() }
        print("TASK69_MEASURED recordings=\(listed.count) openAndRead=\(cold) readAgain=\(again)")
        #expect(listed.map(\.title) == (0..<count).reversed().map { "\($0)" })
        #expect(listed.filter { $0.file == .missing }.count == 100)
        #expect(cold < .seconds(1) && again < .seconds(1))
        await access.close()
    }
}
