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
        // The page names the one that has gone, not the one downloaded last.
        #expect(fixture.downloads.currentItem?.id == fixture.downloads.items[1].id)
        #expect(fixture.downloads.shownTitle == fixture.downloads.items[0].title)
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

    // Only the second check has seen the first original. That counts as much as a first one,
    // also after the last recording: a batch with a missing original is not complete.
    @Test(arguments: [["one", "two", "three"], ["one", "two"]])
    func originalSeenOnlyByASecondCheckIsAnomalousWhenItHasGone(names: [String]) async throws {
        let fixture = try await DownloadFixture(names)
        await fixture.radio.onRequest { request, card in
            if request.file == "one" { card.cards[0].recordings.fault = .silent }
        }
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.originalUnknown))
        await fixture.radio.onRequest { request, card in
            if request.file == "two" { card.cards[0].recordings.entries.removeFirst() }
        }
        await fixture.radio.update { $0.cards[0].recordings.fault = nil }
        await fixture.perform(.checkCard)
        #expect(fixture.downloads.phase == .paused(.originalAnomalous))
        #expect(Array(fixture.originals.prefix(2)) == [.anomalous, .present])
        #expect(await fixture.radio.files == ["one", "two"])
        #expect(try await fixture.storedOutcome(of: "one") == .downloadSucceededCardAnomalous)
        #expect(try await fixture.storedOutcome(of: "two") == .downloadSucceeded)
        await fixture.perform(.end)
        #expect(fixture.downloads.phase == .finished(.partial))
        await fixture.app.close()
    }

    // The second observation is that the first original has gone. Storing it fails.
    @Test func earlierOriginalThatBecomesUnknownStopsTheBatchToo() async throws {
        let failure = FailsOnce(at: 2)
        let fixture = try await DownloadFixture(["one", "two", "three"], storage: DownloadStorage(beforeObserving: { try await failure.pass() }))
        await fixture.radio.onRequest { request, card in
            if request.file == "two" { card.cards[0].recordings.entries.removeFirst() }
        }
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.originalUnknown))
        #expect(fixture.originals == [.unknown, .present, .notChecked])
        await fixture.perform(.checkCard) // looks at the earlier one again as well
        #expect(fixture.downloads.phase == .paused(.originalAnomalous))
        #expect(fixture.originals == [.anomalous, .present, .notChecked])
        #expect(await fixture.radio.files == ["one", "two"])
        await fixture.app.close()
    }

    // KoeKit refuses this card from now on, so "check again" would never get an answer.
    @Test func anotherCardDuringTheCheckIsNamedAndNotCheckedAgain() async throws {
        let fixture = try await DownloadFixture(["one", "two"])
        await fixture.radio.onRequest { request, card in
            guard request.file == "one" else { return }
            let first = card.cards[0]
            var other = DemoCard(id: first.advertisement.id, name: "Get-Synthetic", prefix: 0x11, serial: "SYNTHETIC-OTHER",
                                 key: Synthetic.key, transport: Synthetic.transport)
            other.recordings = first.recordings
            card.cards[0] = other
        }
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.differentCard))
        #expect(fixture.results == [.saved, .waiting] && fixture.originals == [.unknown, .notChecked])
        #expect(await fixture.radio.files == ["one"])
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

    @Test func failedRecordingIsLeftUntilItIsSkipped() async throws {
        let single = try await DownloadFixture(transfer: .breaks(after: 10))
        await single.download()
        #expect(single.downloads.phase == .paused(.interrupted) && single.results == [.failed])
        #expect(single.downloads.shownCount == "还剩 1 条")
        await single.app.close()

        let fixture = try await DownloadFixture(["one", "two"], transfer: .breaks(after: 10))
        await fixture.download()
        #expect(fixture.downloads.phase == .paused(.interrupted) && fixture.results == [.failed, .waiting])
        #expect(fixture.downloads.shownCount == "还剩 2 条")
        await fixture.perform(.skip)
        #expect(fixture.downloads.phase == .paused(.interrupted) && fixture.results == [.skipped, .failed])
        #expect(fixture.downloads.shownCount == "还剩 1 条")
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

    // The gate holds the time between the click and the approval of the new queue. Before a
    // retry the failed queue is still there; cancelling that one would change nothing.
    @Test(arguments: [false, true])
    func currentRecordingCanBeCancelledBeforeItsQueueIsReady(onRetry isRetry: Bool) async throws {
        let gate = DownloadGate(isOpen: isRetry)
        let fixture = try await DownloadFixture(["one", "two"], transfer: .breaks(after: 10),
                                                storage: DownloadStorage(beforeApproval: { await gate.pass() }))
        if isRetry {
            await fixture.download()
            #expect(fixture.downloads.phase == .paused(.interrupted))
            await gate.close()
            fixture.downloads.perform(.retry)
        } else {
            fixture.start()
        }
        let expected = isRetry ? 2 : 1
        #expect(await fixture.card.wait { await gate.arrivals == expected })
        await fixture.radio.update { $0.transfer = .whole }
        #expect(fixture.downloads.canCancelCurrent)
        fixture.downloads.cancelCurrent()
        #expect(fixture.downloads.isCancellingCurrent && !fixture.downloads.canCancelCurrent)
        await gate.open()
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.results == [.cancelled, .saved])
        #expect(!fixture.downloads.isCancellingCurrent)
        let files = isRetry ? ["one", "two"] : ["two"]
        let cancelled = isRetry ? CardCopy.interrupted : CardCopy.notDownloaded
        #expect(await fixture.radio.files == files)
        #expect(try await fixture.copies(["one", "two"]) == [cancelled, .inLibrary])
        #expect(await fixture.app.close())
    }

    // The file is being registered, which is finished first.
    @Test func cancellingTooLateIsNotShownAnyLonger() async throws {
        let gate = DownloadGate()
        let fixture = try await DownloadFixture(storage: FaultyRegistration.storage(RegistrationFaults(gate: gate)))
        fixture.start()
        #expect(await fixture.card.wait { await gate.arrivals == 1 })
        #expect(await fixture.card.wait { fixture.downloads.phase == .running(.saving) })
        fixture.downloads.cancelCurrent()
        #expect(fixture.downloads.isCancellingCurrent)
        await fixture.radio.hold { $0 == .list }
        await gate.open()
        #expect(await fixture.card.wait { await fixture.radio.isHolding })
        #expect(fixture.downloads.phase == .running(.confirming) && fixture.results == [.saved])
        #expect(!fixture.downloads.isCancellingCurrent)
        await fixture.radio.release()
        await fixture.downloads.settle()
        #expect(fixture.downloads.phase == .finished(.completed))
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
        // The card is still there. The download closed the old connection, so a new one is made.
        fixture.card.model.perform(.reconnect)
        await fixture.card.model.settle()
        #expect(fixture.card.model.connectedCard != nil)
        await fixture.app.close()
    }

    // Until the download has closed the lost connection, nothing may connect through it.
    @Test func lostConnectionIsNotUsedAgainWhileTheDownloadEnds() async throws {
        let fixture = try await DownloadFixture(), card = fixture.card.model
        let lent = try #require(card.beginDownload())
        await fixture.radio.dropLinks()
        #expect(await fixture.card.wait { card.phase == .problem(.interrupted) })
        #expect(!card.canPerform(.reconnect) && card.canPerform(.scanAgain))
        card.perform(.reconnect)
        #expect(card.phase == .problem(.interrupted))
        await lent.disconnect()
        card.endDownload(over: lent)
        #expect(card.canPerform(.reconnect) && card.phase == .problem(.interrupted))
        card.perform(.reconnect)
        await card.settle()
        #expect(card.connectedCard != nil)
        await fixture.app.close()
    }

    // The failed read can come first. Its reason must not depend on who is faster.
    @Test func lossThatTheCardPageHasNotHeardOfIsFound() async throws {
        let fixture = try await DownloadFixture(), card = fixture.card.model
        let lent = try #require(card.beginDownload())
        #expect(await card.stillHolds(lent))
        fixture.card.dropLinksBeforeTheModelHearsOfIt()
        #expect(card.holds(lent)) // not heard of yet
        #expect(await !card.stillHolds(lent))
        #expect(card.phase == .problem(.interrupted))
        card.endDownload(over: lent)
        await fixture.app.close()
    }

    // A new scan makes a new connection. The download still has the lost one.
    @Test func newerConnectionIsNeitherTakenOverNorEnded() async throws {
        let fixture = try await DownloadFixture(), card = fixture.card.model
        let lent = try #require(card.beginDownload())
        #expect(card.holds(lent))
        await fixture.radio.dropLinks()
        #expect(await fixture.card.wait { card.phase == .problem(.interrupted) })
        #expect(!card.holds(lent))
        await fixture.card.scan()
        await fixture.card.connect()
        #expect(card.connectedCard != nil)
        #expect(!card.holds(lent) && !card.handOver(lent))
        card.endDownload(over: lent)
        #expect(card.connectedCard != nil && !card.isDownloading)
        await fixture.radio.dropLinks() // still noticed
        #expect(await fixture.card.wait { card.phase == .problem(.interrupted) })
        await lent.disconnect()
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
