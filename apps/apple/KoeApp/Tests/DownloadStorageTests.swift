import Foundation
import KoeDownload
import KoeStore
import Testing
@testable import KoeAppCore

/// Problems on this Mac, what an earlier run left behind, and the order of closing.
@MainActor @Suite struct DownloadStorageTests {
    // MARK: Storing

    @Test func fullDiskIsNamedAndNothingIsCalledSaved() async throws {
        let fixture = try await DownloadFixture(storage: DownloadStorage(fault: .noSpace))
        await fixture.download()
        guard case .paused(.noSpace) = fixture.downloads.phase else {
            Issue.record("unexpected: \(fixture.downloads.phase)")
            return
        }
        #expect(fixture.results == [.failed] && fixture.downloads.savedCount == 0)
        #expect(DownloadProblem.noSpace(nil).actions.contains(.showFolder) && fixture.downloads.folder != nil)
        #expect(try await fixture.copies(["one"]) == [.interrupted])
        await fixture.app.close()
    }

    @Test func folderThatCannotBeWrittenIsNamedAndCanBeRetried() async throws {
        let fixture = try await DownloadFixture()
        let audio = fixture.folder.place.directory.appending(path: "audio")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: audio.path)
        await fixture.download()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: audio.path)
        #expect(fixture.downloads.phase == .paused(.notWritable))
        #expect(await fixture.radio.files.isEmpty) // noticed before the request
        await fixture.perform(.retry)
        #expect(fixture.downloads.phase == .finished(.completed))
        await fixture.app.close()
    }

    @Test func unpublishedFileIsNotCalledSaved() async throws {
        let fixture = try await DownloadFixture(storage: DownloadStorage(fault: .publishFailure))
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.notPublished) && fixture.results == [.failed])
        #expect(fixture.downloads.savedCount == 0)
        await fixture.app.close()
    }

    @Test func savedFileIsRegisteredWithoutAnotherRequest() async throws {
        let fixture = try await DownloadFixture(["one"], storage: DownloadStorage(policy: { RefusesFirstRegistration($0) }))
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.notRegistered) && fixture.results == [.savedNotRegistered])
        #expect(fixture.downloads.savedCount == 0 && fixture.originals == [.notChecked])
        await fixture.perform(.register)
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.results == [.saved])
        #expect(await fixture.radio.files == ["one"])
        #expect(try await fixture.copies(["one"]) == [.inLibrary])
        await fixture.app.close()
    }

    @Test func savedFileIsRegisteredAtTheNextStart() async throws {
        let fixture = try await DownloadFixture(["one"], storage: DownloadStorage(policy: { RefusesFirstRegistration($0) }))
        await fixture.download()
        await fixture.perform(.end)
        await fixture.app.close()

        let again = try await DownloadFixture(["one"], in: fixture.folder)
        await again.downloads.recover()
        #expect(again.downloads.recovered == 1 && again.downloads.interrupted.isEmpty)
        #expect(try await again.copies(["one"]) == [.inLibrary])
        #expect(await again.radio.files.isEmpty)
        await again.app.close()
    }

    // MARK: After the app was killed

    // In another process: KoeKit keeps the library locked for a download that was not ended
    // properly, and only the end of the process frees it. Closing the library is not that.
    @Test func killedDownloadIsShownAsInterruptedAndDoesNotGoOnByItself() async throws {
        let names = ["one", "two"], folder = try TestFolder()
        try await KilledDownload.run(names, in: folder)

        let again = try await DownloadFixture(names, in: folder)
        let scans = await again.radio.scans, attempts = await again.radio.attempts
        await again.downloads.recover()
        #expect(again.downloads.phase == .idle && again.downloads.interrupted.count == 2)
        #expect(again.downloads.interrupted.allSatisfy { !$0.isSaved })
        #expect(await again.radio.scans == scans)
        #expect(await again.radio.attempts == attempts)
        #expect(await again.radio.files.isEmpty)
        #expect(!again.sleep.isHeld)
        await again.download()
        #expect(again.downloads.phase == .finished(.completed))
        #expect(try await again.copies(names) == [.inLibrary, .inLibrary] && again.downloads.interrupted.isEmpty)
        #expect(await again.app.close())
    }

    @Test func nothingIsReportedWithoutAnEarlierDownload() async throws {
        let fixture = try await DownloadFixture()
        await fixture.downloads.recover()
        #expect(fixture.downloads.interrupted.isEmpty && fixture.downloads.recovered == 0 && !fixture.downloads.recoveryFailed)
        await fixture.app.close()
    }

    // MARK: Looking at an earlier run and downloading never overlap

    @Test func downloadWaitsUntilTheEarlierRunWasLookedAt() async throws {
        let gate = Gate()
        let fixture = try await DownloadFixture(storage: DownloadStorage(beforeRecovery: { await gate.pass() }))
        let recovery = Task { await fixture.downloads.recover() }
        #expect(await fixture.card.wait { await gate.arrivals == 1 })
        let requests = await fixture.radio.requests
        fixture.start()
        #expect(await fixture.card.wait { fixture.downloads.isWaiting })
        #expect(fixture.downloads.phase == .running(.recovering) && fixture.downloads.isActive)
        #expect(await fixture.radio.requests == requests)
        await gate.open()
        await recovery.value
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.completed))
        #expect(await fixture.radio.files == ["one"])
        await fixture.app.close()
    }

    // The gate stays closed, so neither can have waited for the earlier run.
    @Test(arguments: [false, true])
    func waitingDownloadCanBeEnded(byQuitting quits: Bool) async throws {
        let gate = Gate()
        let fixture = try await DownloadFixture(storage: DownloadStorage(beforeRecovery: { await gate.pass() }))
        let recovery = Task { await fixture.downloads.recover() }
        #expect(await fixture.card.wait { await gate.arrivals == 1 })
        let requests = await fixture.radio.requests
        fixture.start()
        #expect(await fixture.card.wait { fixture.downloads.isWaiting })
        if quits {
            #expect(await fixture.app.close())
        } else {
            fixture.downloads.cancelAll()
            await fixture.downloads.settle()
        }
        #expect(fixture.downloads.isRecovering && !fixture.downloads.isWaiting)
        #expect(fixture.downloads.phase == .finished(.cancelled) && fixture.results == [.cancelled])
        #expect(await fixture.radio.requests == requests)
        #expect(await fixture.radio.openLinks == 0)
        #expect(!fixture.sleep.isHeld && !fixture.card.model.isDownloading)
        await gate.open()
        await recovery.value
        await fixture.app.close()
    }

    // `recover` is also what the page's button calls.
    @Test(arguments: [false, true])
    func earlierRunIsNotLookedAtDuringADownload(whilePaused isPaused: Bool) async throws {
        let gate = Gate(isOpen: true)
        let fixture = try await DownloadFixture(transfer: isPaused ? .breaks(after: 10) : .stalls(after: 10),
                                                storage: DownloadStorage(beforeRecovery: { await gate.pass() }))
        fixture.start()
        if isPaused {
            await fixture.downloads.settle()
            #expect(fixture.downloads.phase == .paused(.interrupted))
        } else {
            #expect(await fixture.card.wait { fixture.downloads.progress.received == 10 })
        }
        await fixture.downloads.recover()
        #expect(await gate.arrivals == 0)
        #expect(!fixture.downloads.isRecovering)
        fixture.downloads.cancelAll()
        await fixture.downloads.settle()
        #expect(await fixture.card.wait { await gate.arrivals == 1 }) // made up for afterwards
        #expect(await fixture.card.wait { !fixture.downloads.isRecovering })
        #expect(!fixture.downloads.recoveryFailed)
        await fixture.app.close()
    }

    // MARK: Closing

    // The queue is refused before it has taken the library, so there is nothing to keep.
    @Test func queueThatWasNeverApprovedLetsTheLibraryGo() async throws {
        let folder = try TestFolder()
        let state = folder.place.directory.appending(path: "state"), away = folder.url.appending(path: "state-away")
        let storage = DownloadStorage(policy: { policy in
            try? FileManager.default.moveItem(at: state, to: away) // after the checks, before the approval
            return policy
        })
        let fixture = try await DownloadFixture(in: folder, storage: storage)
        await fixture.download()
        try FileManager.default.moveItem(at: away, to: state)
        #expect(fixture.downloads.phase == .paused(.libraryUnavailable) && fixture.results == [.failed])
        #expect(await fixture.radio.files.isEmpty)
        await fixture.perform(.end)
        #expect(await fixture.app.close())
        #expect(!fixture.card.model.isDownloading)
        let again = try await DownloadFixture(in: folder)
        #expect(again.app.library.state == .ready)
        await again.app.close()
    }

    // The settled end of the attempt can only be written while the library is still open.
    @Test func quittingEndsTheDownloadBeforeTheLibraryIsClosed() async throws {
        let names = ["one", "two"]
        let fixture = try await DownloadFixture(names, transfer: .stalls(after: 10))
        fixture.start()
        #expect(await fixture.card.wait { fixture.downloads.progress.received == 10 })
        #expect(await fixture.app.close())
        #expect(fixture.downloads.phase == .finished(.cancelled) && !fixture.sleep.isHeld)
        #expect(await fixture.radio.openLinks == 0)
        #expect(!fixture.downloads.canStart(from: fixture.card.model))

        let again = try await DownloadFixture(names, in: fixture.folder)
        await again.downloads.recover()
        #expect(again.downloads.interrupted.isEmpty && !again.downloads.recoveryFailed)
        #expect(try await again.copies(names) == [.notDownloaded, .notDownloaded])
        await again.app.close()
    }

    // Without ending the queue first, the check after closing finds the library in use and
    // blames another program.
    @Test func failedLibraryEndsTheDownloadBeforeItIsLookedAt() async throws {
        let fixture = try await DownloadFixture(transfer: .stalls(after: 10))
        fixture.start()
        #expect(await fixture.card.wait { fixture.downloads.progress.received == 10 })
        await #expect(throws: LibraryProblem.noAccess) {
            try await fixture.access.use { _ -> Void in throw StoreIssue.storageUnavailable }
        }
        #expect(fixture.downloads.phase == .finished(.cancelled))
        #expect(try await fixture.copies(["one"]) == [.notDownloaded]) // opened again
        await fixture.app.close()
    }

    @Test func queueThatCannotBeEndedIsNotBlamedOnAnotherProgram() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place, beforeClosing: { false })
        await #expect(throws: LibraryProblem.downloadNotFinished) {
            try await access.use { _ -> Void in throw StoreIssue.storageUnavailable }
        }
        await access.close()
    }

    @Test func downloadIsEndedBeforeTheFailedLibraryCloses() async throws {
        let steps = StepLog()
        let folder = try TestFolder()
        var place = folder.place
        place.duringStep = { if $0 == .closed { await steps.add("closed") } }
        let access = LibraryAccess(place: place, beforeClosing: { await steps.add("download ended"); return true })
        await #expect(throws: LibraryProblem.noAccess) {
            try await access.use { _ -> Void in throw StoreIssue.storageUnavailable }
        }
        #expect(await steps.all == ["download ended", "closed"])
        await access.close()
    }
}

private actor StepLog {
    private(set) var all: [String] = []
    func add(_ step: String) { all.append(step) }
}
