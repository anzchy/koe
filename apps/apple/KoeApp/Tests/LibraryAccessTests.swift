import CryptoKit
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

    // Someone put another library where the first one should have been made.
    @Test func otherLibraryAtAnUnconfirmedPlaceIsNotCalledEmpty() async throws {
        let folder = try TestFolder(), other = try TestFolder()
        _ = try await initialize(other)
        let root = try ManagedLibraryRoot(location: folder.place.directory, libraryID: LibraryID())
        try folder.record.save(LibraryRecord(root: root, isCreated: false), replacing: false)
        try FileManager.default.moveItem(at: other.place.directory, to: folder.place.directory)
        let before = try folder.contents()
        #expect(await problem(LibraryAccess(place: folder.place)) == .unfinishedCreation)
        #expect(try folder.contents() == before)
        #expect(LibraryProblem.unfinishedCreation.advice.contains("请先在访达中确认里面没有录音"))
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

    @Test func locationLinkedToAMissingFileIsNotTakenForAnotherProgram() async throws {
        let folder = try TestFolder(), link = folder.place.recordFile
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.url.appending(path: "gone.json"))
        let before = try folder.contents()
        #expect(await problem(LibraryAccess(place: folder.place)) == .placeUnknown)
        #expect(try folder.contents() == before)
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

    // No bytes at all is where an interrupted restore can stop.
    @Test(arguments: [Data(repeating: 0x5A, count: 8_192), Data()])
    func damagedLibraryIsNotAnEmptyOne(bytes: Data) async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        try folder.overwriteDatabase(bytes)
        #expect(await problem(LibraryAccess(place: folder.place)) == .damaged)
        #expect(try Data(contentsOf: folder.database) == bytes)
        #expect(folder.exists(made.file))
    }

    @Test func libraryMadeByANewerAppIsNotCalledDamaged() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        // SQLite keeps user_version in bytes 60 to 63, highest byte first.
        try folder.overwriteDatabase(Data([0, 0, 0, 2]), at: 60, keepingRest: true)
        let before = try Data(contentsOf: folder.database)
        #expect(await problem(LibraryAccess(place: folder.place)) == .needsNewerApp)
        #expect(try Data(contentsOf: folder.database) == before)
        #expect(folder.exists(made.file))
    }

    @Test(arguments: ["library.sqlite", "library-id.json"])
    func folderLackingAFileIsNotCalledMissing(name: String) async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let file = folder.place.directory.appending(path: "state/" + name), away = folder.url.appending(path: name)
        try FileManager.default.moveItem(at: file, to: away)
        let before = try folder.contents(), access = LibraryAccess(place: folder.place)
        #expect(await problem(access) == .incomplete)
        #expect(try folder.contents() == before)
        try FileManager.default.moveItem(at: away, to: file)
        #expect(try await access.recordings().map(\.id) == [made.recording])
        await access.close()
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

    // MARK: Failure and quitting while other calls are running

    /// Stops the access at one step: by default after it closed a failed library
    /// and before it looks for the reason. Nothing here depends on timing.
    private struct StepWindow {
        let place: LibraryPlace
        private let entered: AsyncStream<Void>, enter: AsyncStream<Void>.Continuation
        private let passed: AsyncStream<Void>, pass: AsyncStream<Void>.Continuation
        private let noticed: AsyncStream<Void>, notice: AsyncStream<Void>.Continuation

        init(_ place: LibraryPlace, holding held: LibraryStep = .closed) {
            (entered, enter) = AsyncStream<Void>.makeStream()
            (passed, pass) = AsyncStream<Void>.makeStream()
            (noticed, notice) = AsyncStream<Void>.makeStream()
            var place = place
            place.duringStep = { [enter, passed, notice] step in
                if step == .waiting { notice.finish() }
                guard step == held else { return }
                enter.finish()
                for await _ in passed {}
            }
            self.place = place
        }

        func waitUntilOpen() async { for await _ in entered {} }
        /// Runs a call during the window. Returns once the call waits for the
        /// window to end or, when it wrongly does not wait, has finished.
        func start<Value: Sendable>(_ call: @escaping @Sendable () async throws -> Value) async -> Task<Value, any Error> {
            let task = Task { [notice] in
                defer { notice.finish() }
                return try await call()
            }
            for await _ in noticed {}
            return task
        }
        func end() { pass.finish() }
    }

    // The check for the reason needs the library for itself. Opening it at that
    // moment would be reported as another program using it.
    @Test func callDuringTheCheckWaitsAndIsNotTakenForAnotherProgram() async throws {
        let folder = try TestFolder(), made = try await initialize(folder), window = StepWindow(folder.place)
        let original = try Data(contentsOf: folder.database), access = LibraryAccess(place: window.place)
        _ = try await access.library()
        try folder.overwriteDatabase(Data(repeating: 0x5A, count: 8_192))
        let failing = Task { await problem(access) }
        await window.waitUntilOpen()
        try folder.overwriteDatabase(original) // so that the second call could open it
        let second = await window.start { try await access.recordings().map(\.id) }
        window.end()
        #expect(await failing.value == .noAccess) // the check finds it healthy again
        #expect(try await second.value == [made.recording])
        await access.close()
    }

    @Test func callStillHoldingTheReleasedLibraryContinuesWithTheNewOne() async throws {
        let folder = try TestFolder(), made = try await initialize(folder), access = LibraryAccess(place: folder.place)
        let original = try Data(contentsOf: folder.database)
        let (held, hold) = AsyncStream<Void>.makeStream(), (resumed, resume) = AsyncStream<Void>.makeStream()
        let slow = Task {
            try await access.use { library in
                hold.finish()
                for await _ in resumed {}
                return try await library.recordings().map(\.id.rawValue.uuidString)
            }
        }
        for await _ in held {}
        try folder.overwriteDatabase(Data(repeating: 0x5A, count: 8_192))
        #expect(await problem(access) == .damaged)
        try folder.overwriteDatabase(original)
        resume.finish()
        #expect(try await slow.value == [made.recording])
        await access.close()
    }

    @Test func quittingWaitsForTheCheck() async throws {
        let folder = try TestFolder(), window = StepWindow(folder.place), access = LibraryAccess(place: window.place)
        _ = try await initialize(folder)
        _ = try await access.library()
        try folder.overwriteDatabase(Data(repeating: 0x5A, count: 8_192))
        let failing = Task { await problem(access) }
        await window.waitUntilOpen()
        let hasClosed = OSAllocatedUnfairLock(initialState: false)
        let closing = await window.start { await access.close(); hasClosed.withLock { $0 = true } }
        #expect(!hasClosed.withLock { $0 })
        window.end()
        try await closing.value
        #expect(await failing.value == .damaged)
        #expect(await problem(access) == .noAccess)
    }

    @Test func quittingWhileOpeningNeverHandsOutTheLibrary() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let window = StepWindow(folder.place, holding: .opened), access = LibraryAccess(place: window.place)
        let caller = Task { try await access.library() }
        await window.waitUntilOpen()
        let closing = await window.start { await access.close() }
        window.end()
        await #expect(throws: LibraryProblem.noAccess) { _ = try await caller.value }
        try await closing.value
        let next = LibraryAccess(place: folder.place) // the late library was closed too
        #expect(try await next.recordings().map(\.id) == [made.recording])
        await next.close()
    }

    // Two calls wait for the same opening. Before the second one goes on, the
    // library has already failed for someone else and was closed.
    @Test func callWaitingForTheOpeningNeverGetsAReleasedLibrary() async throws {
        let folder = try TestFolder(), made = try await initialize(folder)
        let original = try Data(contentsOf: folder.database)
        let (entered, enter) = AsyncStream<Void>.makeStream(), (joined, join) = AsyncStream<Void>.makeStream()
        let (resumed, resume) = AsyncStream<Void>.makeStream()
        var place = folder.place
        place.duringStep = { step in
            switch step {
            case .opened:
                enter.finish()
                for await _ in joined {}
            case .waiting:
                join.finish()
                for await _ in resumed {}
            case .closed: break
            }
        }
        let access = LibraryAccess(place: place)
        let first = Task { try await access.library() }
        for await _ in entered {}
        let second = Task { try await access.library() }
        let released = try await first.value
        try folder.overwriteDatabase(Data(repeating: 0x5A, count: 8_192))
        #expect(await problem(access) == .damaged)
        try folder.overwriteDatabase(original)
        resume.finish()
        let current = try await second.value
        #expect(current !== released)
        #expect(try await current.recordings().map(\.id.rawValue.uuidString) == [made.recording])
        await access.close()
    }

    // KoeStore reports entries of its feature list that do not match as a
    // conflict. That concerns the whole library, not the one request.
    @Test func conflictInsideTheLibraryIsNotTakenForAFailedRequest() async throws {
        let folder = try TestFolder(), made = try await initialize(folder), access = LibraryAccess(place: folder.place)
        let library = try await access.library()
        try await RetentionObservationStore(library: library).prepare() // writes the list, as a download does
        let original = try Data(contentsOf: folder.database)
        let checksum = Data(SHA256.hash(data: Data("c1.initial.v1".utf8)).map { String(format: "%02x", $0) }.joined().utf8)
        var changed = original, found = 0
        while let range = changed.range(of: checksum) {
            changed.replaceSubrange(range, with: Data(repeating: 0x30, count: checksum.count))
            found += 1
        }
        #expect(found > 0)
        // Bytes 24 to 27 count the changes. SQLite keeps old pages unless they differ.
        changed[27] &+= 1
        try folder.overwriteDatabase(changed)
        await #expect(throws: StoreIssue.operationConflict) { _ = try await library.recordings() }

        #expect(await problem(access) == .needsNewerApp)
        #expect(try Data(contentsOf: folder.database) == changed)
        try folder.overwriteDatabase(original)
        #expect(try await access.recordings().map(\.id) == [made.recording])
        #expect(try await access.library() !== library)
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
