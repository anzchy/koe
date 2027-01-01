import Foundation
import KoeDownload
import KoeStore
import KoeTransport
import Testing
@testable import KoeAppCore

/// Whole batches over Wi-Fi: KoeKit's own checks, hotspot control, sockets on this Mac's
/// loopback, queue and registration. Only the radio and the network state are simulated.
@MainActor @Suite(.timeLimit(.minutes(1))) struct WiFiTransferTests {
    // MARK: The main path

    @Test func listIsCheckedBeforeAndAfterAndNotDuringTheTransfer() async throws {
        let names = ["one", "two", "three"], fixture = try await WiFiFixture(names)
        #expect(await fixture.offer())
        #expect(fixture.downloads.phase == .running(.switching))
        let before = await fixture.radio.requests
        #expect(!before.contains(.hotspot(true))) // nothing is opened before the user agrees
        #expect(fixture.server.connectionCount == 0)
        fixture.network.start()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.completed))
        #expect(fixture.server.served == names)
        #expect(await fixture.radio.files.isEmpty) // no file over Bluetooth
        let after = await Array(fixture.radio.requests.dropFirst(before.count))
        #expect(after.starts(with: [.hotspot(true), .hotspot(false), .list]))
        #expect(after.dropFirst(2).allSatisfy { $0 == .list })
        #expect(fixture.base.results == [.saved, .saved, .saved] && fixture.base.originals == [.present, .present, .present])
        #expect(try await fixture.base.copies(names) == [.inLibrary, .inLibrary, .inLibrary])
        #expect(fixture.report?.ending == .done && fixture.report?.hotspot == .closed)
        #expect(!fixture.base.sleep.isHeld)
        #expect(await fixture.radio.openLinks == 0)
        await fixture.close()
    }

    @Test func originalIsToBeCheckedUntilTheHotspotIsClosed() async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        fixture.server.hold("two")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        #expect(fixture.base.results == [.saved, .active] && fixture.base.originals == [.pending, .notChecked])
        #expect(fixture.downloads.items.first.map { DownloadText().status($0) } == "已入库 · 卡上原件待核对")
        #expect(try await fixture.base.storedOutcome(of: "one") == .downloadSucceededCardUnconfirmed)
        fixture.server.release()
        #expect(await fixture.isOver())
        #expect(fixture.base.originals == [.present, .present])
        #expect(try await fixture.base.storedOutcome(of: "one") == .downloadSucceeded)
        await fixture.close()
    }

    @Test func missingOriginalIsFoundByTheLastCheck() async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        await fixture.radio.onRequest { request, card in
            if request == .hotspot(false) { card.cards[0].recordings.entries.removeFirst() }
        }
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.originalAbsent))
        #expect(fixture.base.results == [.saved, .saved] && fixture.base.originals == [.absent, .present])
        await fixture.close()
    }

    // MARK: Is it the card?

    @Test func openPortIsOnlyPossiblyTheCard() async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        fixture.server.hold("one")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        #expect(fixture.network.phase == .connected && fixture.network.phase.title == "可能已连上")
        fixture.server.hold("two")
        fixture.server.release()
        #expect(await fixture.wait { fixture.network.phase == .confirmed })
        #expect(fixture.network.phase.title == "已确认是录音卡")
        #expect(await fixture.wait { fixture.server.isHolding })
        fixture.server.release()
        #expect(await fixture.isOver())
        await fixture.close()
    }

    @Test func otherServiceIsNeverCalledTheCard() async throws {
        let fixture = try await WiFiFixture(replies: ["one": .foreign])
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.notTheCard) && fixture.base.results == [.failed])
        #expect(try await fixture.base.copies(["one"]) == [.interrupted])
        // The result of the switch comes first; only then can there be another one.
        #expect(!fixture.downloads.actions.contains(.useWiFi))
        await fixture.finishSwitch()
        #expect(fixture.downloads.actions == [.useWiFi, .useBluetooth, .end])
        await fixture.close()
    }

    @Test(arguments: [(WiFiTransferFailure.connectionRefused, JoinStatus.refused), (.timedOut, .timedOut),
                      (.wifiUnavailable, .notOverWiFi), (.localNetworkDenied, .localNetworkDenied), (.connectionFailed, .unreachable)])
    func eachFailedCheckHasItsOwnHint(failure: WiFiTransferFailure, status: JoinStatus) async throws {
        let fixture = try await WiFiFixture()
        fixture.sockets.fail(with: failure)
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.network.phase == .joining(status) })
        // Once the reason is gone, the same switch goes on.
        fixture.sockets.fail(with: nil)
        fixture.network.checkNow()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.completed))
        await fixture.close()
    }

    // MARK: The approval

    // The same run of the app, from the lapsed check to the saved recording.
    @Test func expiredCheckIsNotAnInterruptionAndCanBeRepeated() async throws {
        let fixture = try await WiFiFixture(approvals: [.zero]) // only the first check has lapsed at once
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .paused(.approvalExpired) && fixture.report?.ending == .expired)
        #expect(fixture.server.connectionCount == 0 && fixture.base.results == [.waiting])
        #expect(await !fixture.radio.isHotspotOn)
        await fixture.finishSwitch()
        fixture.downloads.perform(.useWiFi)
        #expect(await fixture.isAsked())
        fixture.network.start()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.server.served == ["one"])
        #expect(try await fixture.base.copies(["one"]) == [.inLibrary])
        await fixture.close()
    }

    // Typing takes its time, and the check of the list is good for a short one only. That
    // time begins with the check, so nothing may be asked of the card before.
    @Test func loginIsEnteredBeforeTheListIsChecked() async throws {
        let fixture = try await WiFiFixture(hasLogin: false)
        let requests = await fixture.radio.requests, attempts = await fixture.radio.attempts
        fixture.choose()
        #expect(await fixture.wait { fixture.network.phase == .enteringLogin })
        #expect(fixture.downloads.phase == .idle)
        #expect(fixture.network.login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await fixture.network.login.settle()
        #expect(fixture.downloads.phase == .idle)
        #expect(await fixture.radio.requests == requests)
        #expect(await fixture.radio.attempts == attempts)
        fixture.network.useLogin()
        #expect(await fixture.isAsked())
        #expect(await fixture.radio.requests.count > requests.count)
        fixture.network.start()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.report?.ending == .done)
        await fixture.close()
    }

    @Test func loginCanBeEnteredAgainBetweenTheCheckAndTheSwitch() async throws {
        let fixture = try await WiFiFixture(), login = fixture.network.login
        #expect(await fixture.startUntilApproving())
        #expect(login.lock == .transferring)
        await fixture.radio.release()
        #expect(await fixture.isAsked())
        #expect(login.lock == nil)
        login.edit()
        #expect(login.save(name: SyntheticHotspot.newName, phrase: SyntheticHotspot.newPhrase) == nil)
        await login.settle()
        fixture.server.hold("one")
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        #expect(login.lock == .switching && login.name == SyntheticHotspot.newName)
        fixture.server.release()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.completed) && login.lock == nil)
        await fixture.close()
    }

    @Test func cancellingTheLoginChangesNothing() async throws {
        let fixture = try await WiFiFixture(["one", "two"], hasLogin: false), card = fixture.base.card.model
        let requests = await fixture.radio.requests, attempts = await fixture.radio.attempts
        fixture.choose()
        let choice = card.list.choice
        #expect(await fixture.wait { fixture.network.phase == .enteringLogin })
        fixture.network.cancel()
        await fixture.settle()
        #expect(fixture.network.phase == .idle && fixture.downloads.phase == .idle && fixture.downloads.items.isEmpty)
        #expect(choice?.count == 2 && card.list.choice == choice && card.connectedCard != nil)
        #expect(await fixture.radio.requests == requests)
        #expect(await fixture.radio.attempts == attempts)
        #expect(await fixture.store.writes == 0)
        #expect(await fixture.marker.read() == nil)
        #expect(fixture.downloads.canStart(from: card, switching: fixture.network))
        await fixture.close()
    }

    // Another try needs the login as well, which may be gone or damaged by then.
    @Test func anotherTryAlsoAsksForTheLoginFirst() async throws {
        let fixture = try await WiFiFixture()
        #expect(await fixture.offer())
        fixture.network.cancel()
        #expect(await fixture.isOver())
        try await fixture.store.write(CredentialValue(Data()), .hotspot, account: Synthetic.card.serial)
        let requests = await fixture.radio.requests
        fixture.downloads.perform(.useWiFi)
        #expect(await fixture.wait { fixture.network.phase == .enteringLogin })
        #expect(fixture.downloads.phase == .paused(.wifiNotUsed))
        fixture.network.cancel()
        #expect(fixture.downloads.phase == .paused(.wifiNotUsed) && fixture.downloads.actions.contains(.useWiFi))
        fixture.downloads.perform(.useWiFi)
        #expect(await fixture.wait { fixture.network.phase == .enteringLogin })
        fixture.downloads.cancelAll() // from the menu: the question goes away with the batch
        await fixture.settleDownloads()
        #expect(fixture.network.phase == .idle && fixture.downloads.phase == .finished(.cancelled))
        #expect(await fixture.radio.requests == requests)
        await fixture.close()
    }

    // The keychain may ask the user, which takes time. Another click or the return key must
    // not start Bluetooth meanwhile.
    @Test func wiFiStaysTheFirstChoiceWhileItIsPrepared() async throws {
        let fixture = try await WiFiFixture(), card = fixture.base.card.model, downloads = fixture.downloads
        #expect(await fixture.startUntilReadingLogin { fixture.choose() })
        #expect(downloads.offersWiFi(from: card, switching: fixture.network))
        #expect(!downloads.canStart(from: card, switching: fixture.network))
        #expect(downloads.canStart(from: card)) // whoever does not want to wait
        fixture.network.cancel()
        #expect(downloads.canStart(from: card, switching: fixture.network))
        await fixture.store.release()
        await fixture.settle()
        #expect(downloads.phase == .idle)

        await fixture.store.set(failsReads: true)
        fixture.choose()
        #expect(await fixture.wait { fixture.network.phase == .enteringLogin })
        #expect(downloads.offersWiFi(from: card, switching: fixture.network))
        fixture.network.cancel()
        #expect(downloads.canStart(from: card, switching: fixture.network))
        await fixture.store.set(failsReads: false)
        #expect(await fixture.offer())
        fixture.network.cancel()
        #expect(await fixture.isOver())
        await fixture.close()
    }

    @Test func wiFiStaysTheFirstActionWhileItIsPrepared() async throws {
        let fixture = try await WiFiFixture(), downloads = fixture.downloads
        #expect(await fixture.offer())
        fixture.network.cancel()
        #expect(await fixture.isOver())
        #expect(downloads.canPerform(.useWiFi))
        // The login was just read, but it is read again for each try.
        #expect(await fixture.startUntilReadingLogin { downloads.perform(.useWiFi) })
        #expect(downloads.actions == [.useWiFi, .useBluetooth, .end])
        #expect(!downloads.canPerform(.useWiFi) && downloads.canPerform(.useBluetooth) && downloads.canPerform(.end))
        downloads.perform(.useWiFi)
        #expect(downloads.phase == .paused(.wifiNotUsed))
        await fixture.store.release()
        #expect(await fixture.isAsked())
        fixture.network.cancel()
        #expect(await fixture.isOver())
        #expect(downloads.canPerform(.useWiFi))
        await fixture.close()
    }

    enum Instead: CaseIterable, Sendable { case cancelling, ending, bluetooth }

    // The keychain answers when nobody waits for the login any more.
    @Test(arguments: Instead.allCases) func loginIsNotAskedForAfterTheUserChoseOtherwise(instead: Instead) async throws {
        let fixture = try await WiFiFixture(), downloads = fixture.downloads
        #expect(await fixture.offer())
        fixture.network.cancel()
        #expect(await fixture.isOver())
        try await fixture.store.write(CredentialValue(Data()), .hotspot, account: Synthetic.card.serial)
        #expect(await fixture.startUntilReadingLogin { downloads.perform(.useWiFi) })
        switch instead {
        case .cancelling: downloads.cancelAll()
        case .ending: downloads.perform(.end)
        case .bluetooth:
            downloads.perform(.useBluetooth)
            downloads.confirmBluetooth()
        }
        await fixture.settleDownloads()
        #expect(downloads.phase == .finished(instead == .bluetooth ? .completed : instead == .ending ? .partial : .cancelled))
        await fixture.store.release()
        await fixture.settle()
        #expect(fixture.network.phase == .idle && fixture.network.canOffer, "\(instead)")
        await fixture.close()
    }

    @Test func bluetoothFromTheListTakesTheQuestionForTheLoginBack() async throws {
        let fixture = try await WiFiFixture(hasLogin: false), downloads = fixture.downloads
        #expect(await fixture.startUntilReadingLogin { fixture.choose() })
        downloads.start(from: fixture.base.card.model)
        await fixture.settleDownloads()
        #expect(downloads.phase == .finished(.completed) && !downloads.isOverWiFi)
        await fixture.store.release()
        await fixture.settle()
        #expect(fixture.network.phase == .idle && fixture.network.canOffer)
        await fixture.close()
    }

    @Test func changedListOpensNothing() async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        #expect(await fixture.startUntilApproving())
        await fixture.radio.update { $0.cards[0].recordings = DownloadFixture.recordings(["new", "one", "two"]) }
        await fixture.radio.release()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .paused(.listChanged) && fixture.network.phase == .idle)
        #expect(await !fixture.radio.requests.contains(.hotspot(true)))
        await fixture.close()
    }

    @Test func hotspotThatTurnsOffAtOnceIsNotUsed() async throws {
        let fixture = try await WiFiFixture()
        await fixture.radio.update { $0.hotspot = .offAgain }
        #expect(await fixture.run())
        // Noticed while opening, or by the question right after it. KoeKit's tests fix the order.
        #expect(fixture.report?.ending == .notOpened || fixture.report?.ending == .hotspotLost)
        #expect(fixture.downloads.phase == .paused(.wifiStopped) || fixture.downloads.phase == .paused(.hotspotLost))
        #expect(fixture.server.connectionCount == 0 && fixture.base.results == [.waiting])
        await fixture.close()
    }

    /// The Mac never joins, so the card's port is never asked.
    @Test(arguments: [true, false])
    func hotspotThatEndsBeforeTheMacJoinsIsNotWaitedFor(withBluetooth losesBluetooth: Bool) async throws {
        let fixture = try await WiFiFixture()
        await fixture.reader.stayAway()
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.network.phase == .joining(.waiting) })
        if losesBluetooth { await fixture.radio.dropLinks() } else { await fixture.radio.endHotspot() }
        #expect(await fixture.isOver())
        #expect(fixture.report?.ending == .hotspotLost && fixture.downloads.phase == .paused(.hotspotLost))
        #expect(fixture.report?.hotspot == (losesBluetooth ? .unknown : .closed))
        #expect(!fixture.network.mayLoginBeWrong) // the cause is known
        #expect(fixture.server.connectionCount == 0 && fixture.base.results == [.waiting])
        await fixture.close()
    }

    @Test func lostBluetoothEndsTheTransferAfterTheCurrentRecording() async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        fixture.server.hold("one")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        await fixture.radio.dropLinks()
        fixture.server.release()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .paused(.hotspotLost) && fixture.server.served == ["one"])
        #expect(fixture.report?.hotspot == .unknown) // nobody confirmed that it is off
        #expect(fixture.downloads.mayHotspotBeOpen && fixture.network.quitNotice == .cannotClose)
        #expect(fixture.base.results == [.saved, .failed] && fixture.base.originals == [.present, .notChecked])
        await fixture.close()
    }

    @Test func interruptedRecordingIsRepeatedOverWiFi() async throws {
        let names = ["one", "two", "three"], fixture = try await WiFiFixture(names, replies: ["two": .breaks(after: 10)])
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.interrupted) && fixture.base.results == [.saved, .failed, .waiting])
        fixture.server.answer("two", with: .whole)
        await fixture.finishSwitch()
        fixture.downloads.perform(.useWiFi)
        #expect(await fixture.isAsked())
        #expect(fixture.server.served == ["one", "two"]) // not before the user agrees again
        fixture.network.start()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.completed))
        #expect(fixture.server.served == ["one", "two", "two", "three"]) // what is saved is not sent again
        #expect(await fixture.radio.files.isEmpty)
        #expect(fixture.base.results == [.saved, .saved, .saved] && fixture.base.originals == [.present, .present, .present])
        #expect(try await fixture.base.copies(names) == [.inLibrary, .inLibrary, .inLibrary])
        await fixture.close()
    }

    @Test func anotherSwitchIsAboutAllThatAreLeft() async throws {
        let fixture = try await WiFiFixture(["one", "two", "three"], replies: ["two": .breaks(after: 10)])
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.interrupted))
        #expect(fixture.downloads.shownTitle == fixture.downloads.items[1].title && fixture.downloads.shownCount == "还剩 2 条")
        await fixture.finishSwitch()
        fixture.downloads.perform(.useWiFi)
        #expect(await fixture.isAsked())
        #expect(fixture.downloads.phase == .running(.switching))
        #expect(fixture.downloads.shownTitle == nil && fixture.downloads.shownCount == "还剩 2 条")
        fixture.network.cancel()
        await fixture.settle()
        #expect(fixture.downloads.phase == .paused(.wifiNotUsed))
        #expect(fixture.downloads.shownTitle == nil && fixture.downloads.shownCount == "还剩 2 条")
        await fixture.close()
    }

    // MARK: Bluetooth only when the user says so

    @Test func bluetoothNeedsItsOwnConsentAndSendsNothingTwice() async throws {
        let fixture = try await WiFiFixture(["one", "two", "three"], replies: ["two": .breaks(after: 10)])
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.interrupted))
        #expect(fixture.base.results == [.saved, .failed, .waiting] && fixture.base.originals == [.present, .notChecked, .notChecked])
        // Also while the result of the switch is not settled: Bluetooth does not need the network.
        #expect(fixture.downloads.actions.contains(.useBluetooth))
        fixture.downloads.perform(.useBluetooth)
        #expect(fixture.downloads.isConfirmingBluetooth && fixture.downloads.remainingItems.count == 2)
        fixture.downloads.declineBluetooth()
        fixture.downloads.confirmBluetooth() // the question is gone
        await fixture.finishSwitch() // and a restored network starts nothing either
        await fixture.settleDownloads()
        #expect(fixture.downloads.phase == .paused(.interrupted))
        #expect(await fixture.radio.files.isEmpty)
        fixture.downloads.perform(.useBluetooth)
        fixture.downloads.confirmBluetooth()
        await fixture.settleDownloads()
        #expect(fixture.downloads.phase == .finished(.completed))
        #expect(await fixture.radio.files == ["two", "three"])
        #expect(fixture.server.served == ["one", "two"])
        #expect(fixture.base.originals == [.present, .present, .present])
        await fixture.close()
    }

    @Test func bluetoothIsNotOfferedWhileTheNetworkIsWatched() async throws {
        let fixture = try await WiFiFixture(["one", "two"], replies: ["one": .breaks(after: 10)])
        await fixture.radio.hold { $0 == .hotspot(false) }
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { await fixture.radio.isHolding })
        #expect(fixture.network.isSwitching && fixture.downloads.actions.isEmpty)
        fixture.downloads.perform(.useBluetooth)
        #expect(!fixture.downloads.isConfirmingBluetooth)
        await fixture.radio.release()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.actions.contains(.useBluetooth))
        await fixture.close()
    }

    @Test func declinedSwitchChangesNothing() async throws {
        let fixture = try await WiFiFixture()
        #expect(await fixture.offer())
        fixture.network.cancel()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .paused(.wifiNotUsed))
        #expect(fixture.downloads.actions == [.useWiFi, .useBluetooth, .end])
        #expect(await !fixture.radio.requests.contains(.hotspot(true)))
        #expect(await fixture.marker.read() == nil)
        await fixture.perform(.end)
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.base.results == [.cancelled])
        await fixture.close()
    }

    // MARK: Cancelling

    enum Step: CaseIterable, Sendable { case approving, asking, opening, joining, checking, transferring, closing, lastCheck }

    @Test(arguments: Step.allCases) func everyStepCanBeCancelled(step: Step) async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        try await arrive(at: step, fixture)
        fixture.downloads.cancelAll()
        await fixture.radio.release() // a held answer of the card
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.cancelled), "\(step)")
        #expect(await !fixture.radio.isHotspotOn)
        #expect(await fixture.radio.openLinks == 0)
        #expect(fixture.sockets.openCount == 0)
        #expect(!fixture.base.originals.contains(.pending))
        #expect(await fixture.radio.files.isEmpty)
        #expect(!fixture.base.sleep.isHeld)
        await fixture.close()
    }

    private func arrive(at step: Step, _ fixture: WiFiFixture) async throws {
        switch step {
        case .approving:
            try #require(await fixture.startUntilApproving())
            return
        case .asking:
            try #require(await fixture.offer())
            return
        case .opening: await fixture.radio.hold { $0 == .hotspot(true) }
        case .joining: await fixture.reader.stayAway()
        case .checking: fixture.sockets.fail(with: .timedOut)
        case .transferring: fixture.server.hold("one")
        case .closing, .lastCheck: await fixture.radio.hold { $0 == .hotspot(false) }
        }
        try #require(await fixture.offer())
        fixture.network.start()
        switch step {
        case .approving, .asking: break
        case .opening, .closing: try #require(await fixture.wait { await fixture.radio.isHolding })
        case .joining: try #require(await fixture.wait { fixture.network.phase == .joining(.waiting) })
        case .checking: try #require(await fixture.wait { fixture.network.phase == .joining(.timedOut) })
        case .transferring: try #require(await fixture.wait { fixture.server.isHolding })
        case .lastCheck:
            try #require(await fixture.wait { await fixture.radio.isHolding })
            await fixture.radio.hold { $0 == .list }
            // `hold` keeps what is held now; only this lets the closing go on.
            await fixture.radio.release()
            try #require(await fixture.wait { await fixture.radio.isHolding })
            #expect(fixture.downloads.phase == .running(.confirmingAll) && !fixture.downloads.mayHotspotBeOpen)
        }
    }

    @Test func oneRecordingCanBeLeftOut() async throws {
        let fixture = try await WiFiFixture(["one", "two"])
        fixture.server.hold("one")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        #expect(fixture.downloads.canCancelCurrent)
        fixture.downloads.cancelCurrent()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.base.results == [.cancelled, .saved])
        await fixture.close()
    }

    // MARK: Closing that is not confirmed

    @Test func unconfirmedClosingKeepsTheOriginalsToBeChecked() async throws {
        let fixture = try await WiFiFixture(close: .seconds(1))
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.hotspotNotClosed) && fixture.base.originals == [.pending])
        #expect(fixture.report?.hotspot == .stillOpen)
        #expect(fixture.downloads.actions == [.checkCard, .end])
        await fixture.radio.update { $0.hotspot = .works }
        fixture.network.recheck()
        #expect(await fixture.isOver())
        #expect(fixture.report?.hotspot == .closed && !fixture.downloads.mayHotspotBeOpen)
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.base.originals == [.present])
        await fixture.close()
    }

    // The link takes the command and never says so. The switch has to go on all the same.
    @Test func closingGoesOnWhenAWriteNeverReturns() async throws {
        let fixture = try await WiFiFixture()
        await fixture.radio.hold { $0 == .hotspot(false) }
        #expect(await fixture.run())
        #expect(await fixture.radio.requests.filter { $0 == .hotspot(false) }.count == 2) // asked once more
        #expect(fixture.report?.hotspot == .closed && fixture.downloads.phase == .finished(.completed))
        await fixture.close()
    }

    @Test func originalsCanBeCheckedWithoutAConfirmedClosing() async throws {
        let fixture = try await WiFiFixture(close: .seconds(1))
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        await fixture.perform(.checkCard)
        #expect(fixture.downloads.phase == .finished(.completed) && fixture.base.originals == [.present])
        #expect(fixture.report?.hotspot == .stillOpen) // the other result stays as it is
        await fixture.close()
    }

    enum Loss: CaseIterable, Sendable { case checkingTheCard, endingTheBatch, bluetooth }

    // Each of them ends the only connection that could close the hotspot.
    @Test(arguments: Loss.allCases) func quittingPromisesAClosingOnlyWithAConnection(loss: Loss) async throws {
        let fixture = try await WiFiFixture(close: .seconds(1))
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        #expect(!fixture.network.canQuit && fixture.network.quitNotice == .closesAgain)
        switch loss {
        case .checkingTheCard: await fixture.perform(.checkCard)
        case .endingTheBatch: await fixture.perform(.end)
        case .bluetooth: await fixture.radio.dropLinks()
        }
        #expect(await fixture.wait { fixture.network.quitNotice == .cannotClose })
        #expect(!fixture.network.canQuit && fixture.report?.hotspot == .stillOpen)
        await fixture.close()
    }

    enum Gone: CaseIterable, Sendable { case bluetooth, result }

    // The page stays as it is while the way to close the hotspot goes away.
    @Test(arguments: Gone.allCases) func noteAboutTheOpenHotspotPromisesOnlyWhatIsPossible(gone: Gone) async throws {
        let fixture = try await WiFiFixture(close: .seconds(1)), downloads = fixture.downloads
        func note() -> String {
            DownloadText().note(downloads.phase, saved: 1, unregistered: 0, total: 1, canCloseHotspot: downloads.canCloseHotspot)
        }
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        #expect(downloads.phase == .paused(.hotspotNotClosed) && downloads.canCloseHotspot && note().contains("再请录音卡关闭"))
        switch gone {
        case .bluetooth: await fixture.radio.dropLinks()
        case .result: await fixture.finishSwitch()
        }
        #expect(await fixture.wait { !downloads.canCloseHotspot })
        #expect(downloads.phase == .paused(.hotspotNotClosed) && note().contains("无法关闭"))
        await fixture.close()
    }

    // KoeKit's connection is given up only after the answer was noted.
    @Test func quittingWhileBluetoothEndsSaysThatTheHotspotIsClosed() async throws {
        let fixture = try await WiFiFixture()
        fixture.server.hold("one")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        await fixture.radio.holdClosing()
        fixture.server.release()
        #expect(await fixture.wait { await fixture.radio.isHoldingAClosing })
        #expect(!fixture.network.canQuit && fixture.network.quitNotice == .alreadyClosed)
        await fixture.radio.release()
        #expect(await fixture.isOver())
        #expect(fixture.report?.hotspot == .closed && fixture.downloads.phase == .finished(.completed))
        await fixture.close()
    }

    // The user has asked for another closing and then ends the batch. The answer arrives while
    // the batch is ending, which `gate` holds, and must not end it a second time.
    @Test(arguments: [true, false]) func lateClosingDoesNotEndTheBatchAgain(isCancelled: Bool) async throws {
        let gate = DownloadGate()
        let fixture = try await WiFiFixture(["one", "two"], replies: ["two": .breaks(after: 10)],
                                            storage: DownloadStorage(allowsRetiring: { await gate.pass(); return true }), close: .seconds(1))
        await gate.open() // for the first recording
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.hotspotNotClosed) && fixture.base.results == [.saved, .failed])
        await gate.close()
        let earlier = await gate.arrivals
        await fixture.radio.update { $0.hotspot = .works }
        await fixture.radio.hold { $0 == .hotspot(false) }
        fixture.network.recheck()
        #expect(await fixture.wait { await fixture.radio.isHolding })
        if isCancelled { fixture.downloads.cancelAll() } else { fixture.downloads.perform(.end) }
        #expect(await fixture.wait { await gate.arrivals > earlier })
        await fixture.radio.release()
        #expect(await fixture.wait { !fixture.network.isSwitching })
        #expect(fixture.report?.hotspot == .closed && fixture.downloads.phase == .stopping)
        await gate.open()
        await fixture.settleDownloads()
        #expect(fixture.downloads.phase == .finished(isCancelled ? .cancelled : .partial))
        #expect(fixture.base.originals == [.unknown, .notChecked]) // nobody looked again
        await fixture.close()
    }

    // Quitting at that moment still waits for the answer before the library is closed.
    @Test func quittingWaitsForTheRepeatedClosing() async throws {
        let fixture = try await WiFiFixture(close: .seconds(1))
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        await fixture.radio.update { $0.hotspot = .works }
        await fixture.radio.hold { $0 == .hotspot(false) }
        fixture.network.recheck()
        #expect(await fixture.wait { await fixture.radio.isHolding })
        let radio = fixture.radio, quitting = Task { await fixture.endForQuit() }
        #expect(await fixture.wait { !fixture.network.canOffer })
        #expect(await radio.isHotspotOn)
        await radio.release()
        await quitting.value // the order of `AppQuitter`
        #expect(await !radio.isHotspotOn)
        #expect(await fixture.closeLibrary())
        #expect(fixture.downloads.phase == .finished(.cancelled) && !fixture.downloads.holdsLibrary)
        #expect(await radio.openLinks == 0)
        fixture.server.stop()
    }

    @Test func checkWithoutASavedRecordingSaysSo() async throws {
        let fixture = try await WiFiFixture(replies: ["one": .breaks(after: 10)], close: .seconds(1))
        await fixture.radio.update { $0.hotspot = .staysOn }
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.hotspotNotClosed))
        await fixture.radio.hold { $0 == .list }
        fixture.downloads.perform(.checkCard)
        #expect(await fixture.wait { await fixture.radio.isHolding })
        #expect(fixture.downloads.phase == .running(.confirmingAll))
        #expect(fixture.downloads.savedCount == 0 && fixture.downloads.mayHotspotBeOpen) // see `DownloadTextTests`
        await fixture.radio.release()
        #expect(await fixture.isOver())
        #expect(fixture.downloads.phase == .paused(.interrupted))
        // Another try that opens nothing says nothing about the first hotspot.
        await fixture.reader.stayAway() // the hotspot is on, but the Mac has left it
        await fixture.finishSwitch()
        #expect(fixture.downloads.mayHotspotBeOpen) // the user's word is not the card's
        fixture.downloads.perform(.useWiFi)
        #expect(await fixture.isAsked())
        #expect(fixture.downloads.mayHotspotBeOpen)
        await fixture.radio.update { $0.connectFailure = .bluetoothOff }
        fixture.network.start()
        #expect(await fixture.isOver())
        #expect(fixture.report?.hotspot == .notOpened && fixture.downloads.mayHotspotBeOpen)
        await fixture.close()
    }

    // MARK: Files that are here already

    @Test func savedFileIsOnlyRegisteredAgain() async throws {
        let fixture = try await WiFiFixture(["one", "two"], storage: FaultyRegistration.storage(RegistrationFaults(refusals: 1)))
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.notRegistered) && fixture.base.results == [.savedNotRegistered, .waiting])
        await fixture.perform(.register)
        #expect(fixture.downloads.phase == .paused(.wifiStopped)) // the rest waits for the user
        #expect(fixture.base.results == [.saved, .waiting] && fixture.base.originals == [.present, .notChecked])
        #expect(fixture.server.served == ["one"])
        #expect(await fixture.radio.files.isEmpty)
        await fixture.close()
    }

    @Test func unpublishedFileStaysToBeCheckedAndIsNeverPublished() async throws {
        let fixture = try await WiFiFixture(storage: DownloadStorage(fault: .publishFailure))
        #expect(await fixture.run())
        #expect(fixture.downloads.phase == .paused(.unpublished) && fixture.base.results == [.unpublished])
        #expect(fixture.downloads.actions == [.skip, .end] && fixture.downloads.savedCount == 0)
        await fixture.perform(.skip)
        #expect(fixture.downloads.phase == .finished(.partial) && fixture.base.results == [.unpublished])
        await fixture.downloads.recover()
        #expect(fixture.downloads.recovered == 0)
        #expect(try fixture.base.temporaries().count == 1)
        #expect(try await fixture.base.copies(["one"]) != [.inLibrary])
        await fixture.close()
    }

    // MARK: Quitting

    @Test func quittingStopsTheTransferBeforeTheHotspotAndTheLibrary() async throws {
        let fixture = try await WiFiFixture(["one", "two"]), sockets = fixture.sockets
        fixture.server.hold("one")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        let openWhenClosing = Counted()
        await fixture.radio.onRequest { request, _ in
            if request == .hotspot(false) { openWhenClosing.add(sockets.openCount) }
        }
        await fixture.endForQuit() // the order of `AppQuitter`
        #expect(openWhenClosing.values == [0]) // the socket was closed first
        #expect(await !fixture.radio.isHotspotOn)
        #expect(await fixture.marker.read() == .joined)
        #expect(await fixture.closeLibrary())
        #expect(fixture.downloads.phase == .finished(.cancelled) && !fixture.downloads.holdsLibrary)
        #expect(await fixture.radio.openLinks == 0)
        fixture.server.stop()
    }

    @Test func closingTheLibraryAlsoClosesTheHotspot() async throws {
        let fixture = try await WiFiFixture()
        fixture.server.hold("one")
        #expect(await fixture.offer())
        fixture.network.start()
        #expect(await fixture.wait { fixture.server.isHolding })
        #expect(await fixture.stopDownloads())
        #expect(await !fixture.radio.isHotspotOn)
        #expect(fixture.downloads.phase == .finished(.cancelled))
        await fixture.close()
    }

    // Killed in the middle: the switch and the download each left their own trace.
    @Test func bothNoticesAreShownAndNothingStartsByItself() async throws {
        let names = ["one", "two"], folder = try TestFolder()
        try await KilledDownload.run(names, in: folder)
        let fixture = try await WiFiFixture(names, in: folder, marker: MemorySwitchMarker(.joined))
        let attempts = await fixture.radio.attempts, requests = await fixture.radio.requests
        fixture.network.load()
        await fixture.settle()
        await fixture.downloads.recover()
        #expect(fixture.report?.ending == .lastTime && fixture.network.isPresented)
        #expect(fixture.downloads.interrupted.count == 2 && fixture.downloads.phase == .idle)
        fixture.base.card.model.list.selectAllNew()
        #expect(!fixture.downloads.canStart(from: fixture.base.card.model, switching: fixture.network))
        #expect(!fixture.downloads.offersWiFi(from: fixture.base.card.model, switching: fixture.network)) // only Bluetooth, as before
        await fixture.finishSwitch()
        #expect(fixture.network.phase == .idle && fixture.downloads.interrupted.count == 2) // one does not clear the other
        #expect(await fixture.radio.attempts == attempts)
        #expect(await fixture.radio.requests == requests)
        #expect(fixture.server.connectionCount == 0)
        await fixture.close()
    }
}

/// Numbers noted from any thread.
private final class Counted: @unchecked Sendable {
    private let lock = NSLock()
    private var noted: [Int] = []
    var values: [Int] { lock.withLock { noted } }
    func add(_ value: Int) { lock.withLock { noted.append(value) } }
}
