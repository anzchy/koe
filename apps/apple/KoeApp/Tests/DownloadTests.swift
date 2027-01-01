import Foundation
import KoeProtocol
import KoeStore
import Testing
@testable import KoeAppCore

/// Downloads from the simulated card into a real library, through KoeKit's own connection,
/// queue, checks and registration.
@MainActor @Suite struct DownloadTests {
    // MARK: The main path

    @Test func chosenRecordingsAreSavedOneAfterTheOther() async throws {
        let names = ["one", "two", "three"]
        let fixture = try await DownloadFixture(names)
        #expect(fixture.downloads.canStart(from: fixture.card.model) == false) // nothing chosen yet
        await fixture.download()
        #expect(fixture.downloads.phase == .finished(.completed))
        #expect(fixture.results == [.saved, .saved, .saved] && fixture.originals == [.present, .present, .present])
        #expect(await fixture.radio.files == names)
        #expect(try await fixture.copies(names) == [.inLibrary, .inLibrary, .inLibrary])
        #expect(fixture.downloads.interrupted.isEmpty && fixture.downloads.remainingCount == 0)
        await fixture.app.close()
    }

    @Test func libraryPageShowsTheRecordingAndTheCardIsReleased() async throws {
        let fixture = try await DownloadFixture()
        await fixture.download()
        #expect(await fixture.card.wait { fixture.app.library.count == 1 })
        #expect(fixture.card.model.connectedCard == nil && fixture.card.model.notice == .downloadEnded)
        #expect(!fixture.card.model.isDownloading)
        #expect(await fixture.radio.openLinks == 0)
        await fixture.reconnect()
        #expect(fixture.card.model.list.recordings.map(\.copy) == [.inLibrary])
        #expect(fixture.card.model.list.newCount == 0)
        await fixture.app.close()
    }

    @Test func recordingAlreadyInTheLibraryIsNotRequestedAgain() async throws {
        let fixture = try await DownloadFixture()
        fixture.card.model.list.selectAllNew()
        // It arrives after the list was compared, so only the check before the download can notice.
        let entry = try #require(DownloadFixture.recordings(["one"]).entries.first)
        let bytes = DownloadFixture.audio("one")
        _ = try await SyntheticRecording.register(in: fixture.access.library(), name: "one", time: entry.recordedTime,
                                                  serial: Synthetic.card.serial, bytes: bytes)
        fixture.downloads.start(from: fixture.card.model)
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.results == [.alreadySaved])
        #expect(await fixture.radio.files.isEmpty)
        await fixture.app.close()
    }

    // MARK: One by one

    // The list after the first file is held, so nothing can depend on timing.
    @Test func nextFileIsRequestedOnlyAfterTheOriginalWasSeenAgain() async throws {
        let fixture = try await DownloadFixture(["one", "two"])
        await fixture.radio.hold { $0.file == "one" }
        fixture.start()
        #expect(await fixture.card.wait { await fixture.radio.isHolding })
        await fixture.radio.hold { $0 == .list }
        await fixture.radio.release()
        #expect(await fixture.card.wait { await fixture.radio.isHolding })
        #expect(fixture.downloads.phase == .running(.confirming))
        #expect(fixture.results == [.saved, .waiting] && fixture.originals == [.notChecked, .notChecked])
        #expect(await fixture.radio.files == ["one"])
        await fixture.radio.release()
        await fixture.downloads.settle()
        #expect(await fixture.radio.files == ["one", "two"])
        #expect(fixture.downloads.phase == .finished(.completed))
        await fixture.app.close()
    }

    @Test func missingOriginalStopsTheBatchAndKeepsTheRecording() async throws {
        let fixture = try await DownloadFixture(["one", "two"])
        await fixture.radio.onRequest { request, card in
            if request.file == "one" { card.cards[0].recordings.entries.removeFirst() }
        }
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.originalAbsent))
        #expect(fixture.results == [.saved, .waiting] && fixture.originals == [.absent, .notChecked])
        #expect(await fixture.radio.files == ["one"])
        await fixture.perform(.end)
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.results == [.saved, .cancelled])
        #expect(try await fixture.copies(["one", "two"]) == [.inLibrary, .notDownloaded])
        await fixture.app.close()
    }

    @Test func originalThatGoesMissingLaterIsAnomalous() async throws {
        let fixture = try await DownloadFixture(["one", "two", "three"])
        await fixture.radio.onRequest { request, card in
            if request.file == "two" { card.cards[0].recordings.entries.removeFirst() }
        }
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.originalAnomalous))
        #expect(fixture.results == [.saved, .saved, .waiting] && fixture.originals == [.anomalous, .present, .notChecked])
        #expect(await fixture.radio.files == ["one", "two"])
        await fixture.perform(.end)
        #expect(try await fixture.copies(["one", "two"]) == [.inLibrary, .inLibrary])
        await fixture.app.close()
    }

    @Test func unknownOriginalStopsUntilTheListCouldBeRead() async throws {
        let fixture = try await DownloadFixture(["one", "two"])
        await fixture.radio.onRequest { request, card in
            if request.file == "one" { card.cards[0].recordings.fault = .silent }
        }
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.originalUnknown))
        #expect(fixture.results == [.saved, .waiting] && fixture.originals == [.unknown, .notChecked])
        #expect(await fixture.radio.files == ["one"])
        await fixture.radio.onRequest(nil)
        await fixture.radio.update { $0.cards[0].recordings.fault = nil }
        await fixture.perform(.checkCard)
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.originals == [.present, .present])
        #expect(await fixture.radio.files == ["one", "two"])
        await fixture.app.close()
    }

    // MARK: A changed list, and the retry in a reopened library

    @Test func refusedCheckCanBeDownloadedAfterReopeningAndChoosingAgain() async throws {
        let fixture = try await DownloadFixture(["one"])
        #expect(await fixture.startUntilFirstCheck())
        await fixture.radio.update { $0.cards[0].recordings = DownloadFixture.recordings(["new", "one"]) }
        await fixture.radio.release()
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .paused(.listChanged))
        #expect(await fixture.radio.files.isEmpty) // refused before any request
        #expect(DownloadProblem.listChanged.actions == [.end])
        await fixture.perform(.end)
        #expect(fixture.downloads.interrupted.map(\.isSaved) == [false])
        #expect(await fixture.app.close())

        let again = try await DownloadFixture(["new", "one"], in: fixture.folder)
        // What KoeKit offers for reopening, beyond what the app runs itself.
        _ = try await DownloadRegistrationHandoff(library: again.access.library()).reconcile()
        await again.downloads.recover()
        #expect(again.downloads.interrupted.count == 1 && !again.downloads.recoveryFailed)
        #expect(try await again.copies(["new", "one"]) == [.notDownloaded, .interrupted])
        #expect(await again.radio.files.isEmpty) // nothing starts by itself
        await again.download("one")
        #expect(again.downloads.phase == .finished(.completed) && again.results == [.saved])
        #expect(await again.radio.files == ["one"])
        #expect(try await again.copies(["new", "one"]) == [.notDownloaded, .inLibrary])
        #expect(again.downloads.interrupted.isEmpty)

        // The second attempt continues the first one instead of standing next to it.
        let store = TaskJournalStore(library: try await again.access.library())
        let batches = try await store.batches()
        #expect(batches.count == 1)
        let batch = try #require(batches.first)
        #expect(try await store.history(for: batch.id)?.items.first?.attempts.count == 2)
        await again.app.close()
    }

    // MARK: Retry, skip, end

    @Test func brokenTransferIsRetriedFromTheStart() async throws {
        let fixture = try await DownloadFixture(["one", "two"], transfer: .breaks(after: 10))
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.interrupted) && fixture.results == [.failed, .waiting])
        #expect(try await fixture.copies(["one"]) == [.interrupted])
        await fixture.radio.update { $0.transfer = .whole }
        await fixture.perform(.retry)
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.results == [.saved, .saved])
        #expect(await fixture.radio.files == ["one", "one", "two"])
        #expect(try await fixture.copies(["one", "two"]) == [.inLibrary, .inLibrary])
        await fixture.app.close()
    }

    @Test func retryCanFailAndBeRepeated() async throws {
        let fixture = try await DownloadFixture(transfer: .breaks(after: 10))
        await fixture.download()
        await fixture.perform(.retry)
        #expect(fixture.downloads.phase == .paused(.interrupted))
        await fixture.radio.update { $0.transfer = .whole }
        await fixture.perform(.retry)
        #expect(fixture.downloads.phase == .finished(.completed))
        #expect(await fixture.radio.files == ["one", "one", "one"])
        await fixture.app.close()
    }

    @Test func skippedRecordingIsLeftOut() async throws {
        let fixture = try await DownloadFixture(["one", "two"])
        await fixture.radio.onRequest { request, card in
            if let file = request.file { card.transfer = file == "one" ? .breaks(after: 10) : .whole }
        }
        await fixture.download()
        await fixture.perform(.skip)
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.results == [.skipped, .saved])
        #expect(try await fixture.copies(["one", "two"]) == [.interrupted, .inLibrary])
        await fixture.app.close()
    }

    @Test func endingLeavesTheOthersToBeChosenAgain() async throws {
        let fixture = try await DownloadFixture(["one", "two"], transfer: .damaged)
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.badContent))
        await fixture.perform(.end)
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.results == [.failed, .cancelled])
        #expect(await fixture.radio.files == ["one"])
        await fixture.radio.update { $0.transfer = .whole }
        await fixture.reconnect()
        #expect(fixture.card.model.list.newCount == 2)
        await fixture.download()
        #expect(fixture.downloads.phase == .finished(.completed))
        await fixture.app.close()
    }

    @Test func actionsThatAreNotOfferedDoNothing() async throws {
        let fixture = try await DownloadFixture(transfer: .breaks(after: 10))
        await fixture.download()
        for action in [DownloadAction.register, .checkCard, .showFolder] {
            await fixture.perform(action)
            #expect(fixture.downloads.phase == .paused(.interrupted))
        }
        await fixture.app.close()
    }

    // MARK: Cancelling

    @Test func currentRecordingCanBeCancelledAlone() async throws {
        let fixture = try await DownloadFixture(["one", "two"], transfer: .stalls(after: 10))
        fixture.start()
        #expect(await fixture.card.wait { fixture.downloads.progress.received == 10 })
        #expect(fixture.downloads.canCancelCurrent && fixture.downloads.remainingCount == 2)
        await fixture.radio.update { $0.transfer = .whole }
        fixture.downloads.cancelCurrent()
        #expect(fixture.downloads.isCancellingCurrent && !fixture.downloads.canCancelCurrent)
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.results == [.cancelled, .saved])
        #expect(try await fixture.copies(["one", "two"]) == [.notDownloaded, .inLibrary])
        await fixture.app.close()
    }

    @Test func cancellingTheBatchEndsTheConnectionAndKeepsWhatWasSaved() async throws {
        let fixture = try await DownloadFixture(["one", "two", "three"])
        await fixture.radio.onRequest { request, card in
            if request.file == "two" { card.transfer = .stalls(after: 10) }
        }
        fixture.start()
        #expect(await fixture.card.wait { fixture.results[1] == .active && fixture.downloads.progress.received == 10 })
        fixture.downloads.cancelAll()
        #expect(fixture.downloads.phase == .stopping)
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.cancelled) && fixture.results == [.saved, .cancelled, .cancelled])
        #expect(await fixture.radio.openLinks == 0)
        #expect(await fixture.radio.files == ["one", "two"])
        #expect(try await fixture.copies(["one", "two", "three"]) == [.inLibrary, .notDownloaded, .notDownloaded])
        #expect(fixture.downloads.interrupted.isEmpty)
        await fixture.app.close()
    }

    // The card never answers this check; only closing the connection ends it.
    @Test func batchCanBeCancelledWhileTheListIsChecked() async throws {
        let fixture = try await DownloadFixture(["one", "two"])
        #expect(await fixture.startUntilFirstCheck())
        fixture.downloads.cancelAll()
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.cancelled))
        #expect(await fixture.radio.files.isEmpty)
        #expect(await fixture.radio.openLinks == 0)
        await fixture.app.close()
    }

    // MARK: The connection

    @Test func takingOverTheConnectionIsNotALostOne() async throws {
        let fixture = try await DownloadFixture(transfer: .stalls(after: 10))
        let card = fixture.card.model
        #expect(card.notice == .keySaved) // from pairing
        fixture.start()
        #expect(await fixture.card.wait { fixture.downloads.progress.received == 10 })
        #expect(card.connectedCard != nil && card.isDownloading)
        #expect(card.notice == .keySaved) // a lost connection would have cleared it
        #expect(!card.list.canRefresh && card.list.choice == nil && !card.list.recordings.isEmpty)
        card.disconnect() // the download has to be cancelled instead
        #expect(card.connectedCard != nil)
        fixture.downloads.cancelAll()
        await fixture.downloads.settle()
        await fixture.app.close()
    }

    @Test func connectionLostBeforeTheDownloadIsAProblem() async throws {
        let fixture = try await DownloadFixture()
        await fixture.radio.hold { $0 == .list }
        fixture.start()
        #expect(await fixture.card.wait { await fixture.radio.isHolding })
        await fixture.radio.dropLinks()
        #expect(await fixture.card.wait { fixture.card.model.phase == .problem(.interrupted) })
        await fixture.radio.release()
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.failed(.connectionLost)))
        #expect(fixture.card.model.phase == .problem(.interrupted) && !fixture.card.model.isDownloading)
        #expect(await fixture.radio.files.isEmpty)
        await fixture.app.close()
    }

    // MARK: Idle sleep

    @Test func sleepIsHeldOffOnlyWhileSomethingIsDone() async throws {
        let fixture = try await DownloadFixture(transfer: .breaks(after: 10))
        #expect(fixture.sleep.holds == 0)
        fixture.start()
        #expect(fixture.sleep.isHeld)
        await fixture.downloads.settle()
        #expect(!fixture.sleep.isHeld) // waiting for the user
        await fixture.radio.update { $0.transfer = .stalls(after: 10) }
        fixture.downloads.perform(.retry)
        #expect(fixture.sleep.isHeld)
        #expect(await fixture.card.wait { fixture.downloads.progress.received == 10 })
        fixture.downloads.cancelAll()
        await fixture.downloads.settle()
        #expect(!fixture.sleep.isHeld && fixture.sleep.holds == 2)
        await fixture.app.close()
    }

    @Test func sleepIsAllowedAfterSuccess() async throws {
        let fixture = try await DownloadFixture()
        await fixture.download()
        #expect(!fixture.sleep.isHeld && fixture.sleep.holds == 1)
        await fixture.app.close()
    }
}
