import AppKit
import KoeTransport
import Testing
@testable import KoeAppCore
@testable import KoeAppUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct NetworkSwitchModelTests {
    // MARK: The whole way

    @Test func switchRunsInOrderAndReportsEachResultSeparately() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.run(hotspot)
        #expect(await hotspot.events == [.open, .check, .use, .close])
        #expect(await hotspot.markerAtOpening == .joined) // written before anything happened
        #expect(fixture.report == SwitchReport(ending: .done, hotspot: .closed, left: .yes, original: .likely, internet: .reported))
    }

    @Test func nothingHappensBeforeTheUserAgrees() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.offer(hotspot)
        #expect(fixture.model.phase == .confirming([]))
        #expect(await hotspot.events.isEmpty)
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
        fixture.model.cancel()
        #expect(fixture.model.phase == .idle)
        fixture.model.start() // no longer offered
        await fixture.model.settle()
        #expect(await hotspot.events.isEmpty)
    }

    @Test func confirmationNamesWhatIsSpecial() async {
        func notes(_ reading: WiFiReading) async -> SwitchPhase {
            let fixture = SwitchFixture(reading)
            await fixture.offer(fixture.hotspot())
            return fixture.model.phase
        }
        #expect(await notes(.off) == .confirming([.wifiOff]))
        #expect(await notes(.similarHome) == .confirming([.similarRange]))
        #expect(await notes(.joined("10.1.2.3", gateway: "10.1.2.1", other: true, vpn: true)) == .confirming([.otherNetwork, .vpn]))
    }

    @Test(arguments: [(WiFiReading.missing, SwitchRefusal.noAdapter), (.several, .severalAdapters), (.noAddress, .unsettled)])
    func unclearStartIsRefused(reading: WiFiReading, refusal: SwitchRefusal) async {
        let fixture = SwitchFixture(reading), hotspot = fixture.hotspot()
        await fixture.offer(hotspot)
        #expect(fixture.model.phase == .refused(refusal))
        #expect(await hotspot.events.isEmpty)
    }

    @Test func networkThatKeepsChangingIsNotSwitched() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.network.alternate([.home, .office])
        await fixture.offer(hotspot)
        #expect(fixture.model.phase == .refused(.unsettled))
    }

    // The network may have changed while the question was shown.
    @Test func originalNetworkIsReadWhenTheUserAgrees() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(returned: .office)
        await fixture.offer(hotspot)
        await fixture.network.show(.office)
        fixture.model.start()
        await fixture.model.settle()
        #expect(fixture.report?.original == .likely)
    }

    @Test func withoutTheHotspotLoginNothingStarts() async {
        let fixture = SwitchFixture(hasLogin: false), hotspot = fixture.hotspot()
        await fixture.run(hotspot)
        #expect(await hotspot.events.isEmpty)
        #expect(fixture.model.login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await fixture.model.login.settle()
        fixture.model.start()
        await fixture.model.settle()
        #expect(fixture.report?.ending == .done)
    }

    @Test func markerThatCannotBeWrittenStopsTheSwitch() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(failsSaving: true)), hotspot = fixture.hotspot()
        await fixture.run(hotspot)
        #expect(fixture.model.phase == .refused(.notRecorded))
        #expect(await hotspot.events.isEmpty && fixture.model.canQuit)
    }

    // MARK: Joining

    @Test func addressAloneIsNotCalledConnected() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.gate(.check).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.check).arrival()
        #expect(fixture.model.phase == .joining(.checking))
        #expect(await hotspot.count(.use) == 0)
        await hotspot.gate(.check).open()
        await fixture.model.settle()
        #expect(await hotspot.count(.use) == 1)
    }

    // Each reading differs from the one before, so none may be believed yet.
    @Test func changingAddressIsNotCheckedYet() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(joined: nil)
        await hotspot.gate(.open).close()
        await hotspot.gate(.check).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.open).arrival()
        let before = await fixture.network.reads
        let other = WiFiReading.joined("192.168.0.51", gateway: nil)
        await fixture.network.show(.card, after: [.noAddress, .card, other])
        await hotspot.gate(.open).open()
        await hotspot.gate(.check).arrival()
        #expect(await fixture.network.reads - before == 3 + 3) // three that passed, then three equal ones
        await hotspot.gate(.check).open()
        await fixture.model.settle()
    }

    // An open port proves nothing. Only the first real reply does.
    @Test func reachablePortIsOnlyPossiblyTheCard() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.reply.close()
        await hotspot.gate(.use).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.reply.arrival()
        #expect(fixture.model.phase == .connected)
        await hotspot.reply.open()
        await hotspot.gate(.use).arrival()
        #expect(fixture.model.phase == .confirmed)
        await hotspot.gate(.use).open()
        await fixture.model.settle()
        #expect(fixture.report?.ending == .done)
    }

    // The reply may arrive while the user stops the transfer.
    @Test func lateReplyDoesNotUndoTheCancelling() async {
        let fixture = SwitchFixture(), hotspot = LateHotspot(fixture.network)
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        await fixture.model.settle()
        fixture.model.start()
        #expect(await hotspot.beforeReply.isReached())
        fixture.model.cancel()
        await hotspot.beforeReply.open()
        #expect(await hotspot.afterReply.isReached())
        #expect(fixture.model.phase == .closing)
        await hotspot.afterReply.open()
        await fixture.model.settle()
        #expect(fixture.report?.ending == .cancelled)
    }

    @Test(arguments: [SwitchEnding.expired, .hotspotLost])
    func checkThatCannotHelpAnyMoreEndsTheSwitch(ending: SwitchEnding) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(answers: [.over(ending)])
        await fixture.run(hotspot)
        #expect(await hotspot.events == [.open, .check, .close])
        #expect(fixture.report?.ending == ending)
        let second = SwitchFixture(), stopped = second.hotspot(refusal: SwitchStopped(ending: ending))
        await second.run(stopped)
        #expect(await stopped.events == [.open, .close])
        #expect(second.report?.ending == ending)
    }

    @Test func missingPermissionIsNotCheckedAgainByItself() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(answers: [.localNetworkDenied])
        await fixture.run(hotspot) // until the time for joining is over
        #expect(await hotspot.events == [.open, .check, .close])
        #expect(fixture.report?.ending == .notJoined)
    }

    @Test(arguments: [CardCheck.unreachable, .refused, .timedOut, .notOverWiFi])
    func cardThatIsNotReadyYetIsAskedAgain(answer: CardCheck) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(answers: [answer, answer, .reachable])
        await fixture.run(hotspot)
        #expect(await hotspot.events == [.open, .check, .check, .check, .use, .close])
    }

    @Test func userCanAskForAnotherCheck() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(answers: [.localNetworkDenied, .reachable])
        await hotspot.gate(.check).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.check).arrival()
        await fixture.ticks.close()
        await hotspot.gate(.check).open()
        await fixture.ticks.arrival()
        #expect(fixture.model.phase == .joining(.localNetworkDenied))
        fixture.model.checkNow()
        await fixture.ticks.open()
        await fixture.model.settle()
        #expect(fixture.report?.ending == .done)
    }

    // At home in the card's range: the addresses prove nothing until they changed.
    @Test func similarNetworkIsNotContactedUntilItChangedOrTheUserAsks() async {
        let still = SwitchFixture(.similarHome), untouched = still.hotspot(joined: nil, returned: nil)
        await still.run(untouched)
        #expect(await untouched.events == [.open, .close])
        #expect(still.report?.left == .unknown && still.report?.original == .unknown)

        let moved = SwitchFixture(.similarHome), joined = moved.hotspot(returned: .similarHome)
        await moved.run(joined)
        #expect(await joined.count(.use) == 1)
        #expect(moved.report?.original == .unknown) // and not "likely"

        let asked = SwitchFixture(.similarHome), same = asked.hotspot(joined: nil, returned: nil)
        await same.gate(.open).close()
        await asked.offer(same)
        asked.model.start()
        await same.gate(.open).arrival()
        await asked.ticks.close()
        await same.gate(.open).open()
        await asked.ticks.arrival()
        #expect(asked.model.phase == .joining(.similarRange))
        asked.model.checkNow()
        await asked.ticks.open()
        await asked.model.settle()
        #expect(await same.count(.use) == 1)
    }

    @Test(arguments: [(WiFiReading.off, JoinStatus.wifiOff), (.noAddress, .noAddress), (.several, .cannotTell), (.office, .waiting)])
    func waitingSaysWhatIsSeen(reading: WiFiReading, status: JoinStatus) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(joined: reading)
        await hotspot.gate(.open).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.open).arrival()
        await fixture.ticks.close()
        await hotspot.gate(.open).open()
        await fixture.ticks.arrival()
        #expect(fixture.model.phase == .joining(status))
        fixture.model.cancel()
        await fixture.ticks.open()
        await fixture.model.settle()
    }

    // MARK: Failing and cancelling

    @Test func hotspotThatDidNotOpenIsStillClosedAndChecked() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(closures: [.notOpened], refusal: StubHotspot.Refused())
        await fixture.run(hotspot)
        #expect(await hotspot.events == [.open, .close])
        #expect(fixture.report == SwitchReport(ending: .notOpened, hotspot: .notOpened, left: .yes, original: .likely, internet: .reported))
    }

    @Test(arguments: [StubHotspot.Event.open, .check, .use])
    func cancellingAnyStepClosesTheHotspotAndChecks(step: StubHotspot.Event) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.gate(step).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(step).arrival()
        #expect(!fixture.model.canQuit)
        fixture.model.cancel()
        #expect(fixture.model.phase == .closing) // at once
        await fixture.model.settle()
        #expect(await hotspot.events.last == .close)
        #expect(await hotspot.count(.close) == 1)
        #expect(await hotspot.count(.use) == (step == .use ? 1 : 0))
        #expect(fixture.report?.ending == .cancelled && fixture.report?.original == .likely)
    }

    @Test func cancellingWhileWaitingForTheUserAlsoChecks() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(joined: nil, returned: nil)
        await hotspot.gate(.open).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.open).arrival()
        await fixture.ticks.close()
        await hotspot.gate(.open).open()
        await fixture.ticks.arrival()
        #expect(fixture.model.phase == .joining(.waiting))
        fixture.model.cancel()
        await fixture.ticks.open()
        await fixture.model.settle()
        #expect(await hotspot.events == [.open, .close])
        #expect(fixture.report?.ending == .cancelled)
    }

    @Test func cancellingBeforeTheRecordChangesNothing() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.offer(hotspot)
        await fixture.ticks.close()
        fixture.model.start()
        await fixture.ticks.arrival()
        #expect(fixture.model.phase == .preparing)
        fixture.model.cancel()
        await fixture.ticks.open()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && fixture.model.canQuit)
        #expect(await hotspot.events.isEmpty)
        #expect(await fixture.marker.read() == nil)
    }

    // The button can be pressed before the first step has begun.
    @Test func cancellingAtOnceIsNotLost() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.offer(hotspot)
        fixture.model.start()
        fixture.model.cancel()
        await fixture.model.settle()
        #expect(await hotspot.events.isEmpty)
        #expect(fixture.model.phase == .idle)
        await fixture.run(hotspot) // and does not stop the next one
        #expect(fixture.report?.ending == .done)
    }

    @Test func lookingAtTheNetworkCanBeCancelled() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.ticks.close()
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        await fixture.ticks.arrival()
        #expect(fixture.model.phase == .looking)
        fixture.model.cancel()
        #expect(fixture.model.phase == .idle)
        await fixture.ticks.open()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle)
    }

    // Whoever offered it has to go on, however early it ended.
    @Test func everyOfferThatIsNotUsedIsToldSoOnce() async {
        let fixture = SwitchFixture(), first = UnusedHotspot(), second = UnusedHotspot()
        #expect(fixture.model.canOffer)
        fixture.model.offer(first, account: SyntheticHotspot.account)
        #expect(!fixture.model.canOffer)
        fixture.model.offer(second, account: SyntheticHotspot.account) // one at a time
        #expect(second.count == 1 && first.count == 0)
        fixture.model.cancel() // before anything is shown
        await fixture.model.settle()
        #expect(first.count == 1 && fixture.model.phase == .idle && fixture.model.canOffer)

        let asked = UnusedHotspot()
        fixture.model.offer(asked, account: SyntheticHotspot.account)
        await fixture.model.settle()
        #expect(fixture.model.phase == .confirming([]))
        fixture.model.cancel()
        #expect(asked.count == 1)

        let quitting = UnusedHotspot()
        fixture.model.offer(quitting, account: SyntheticHotspot.account)
        await fixture.model.settle()
        await fixture.model.endForQuit()
        #expect(quitting.count == 1 && !fixture.model.canOffer)
    }

    @Test func earlierSwitchTurnsANewOneAway() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined)), hotspot = UnusedHotspot()
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        await fixture.model.settle()
        #expect(hotspot.count == 1 && fixture.report?.ending == .lastTime && !fixture.model.canOffer)
    }

    // Stopping the wait is no proof of anything.
    @Test func stoppingTheWaitReportsUnknown() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.gate(.close).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.close).arrival()
        await fixture.ticks.close()
        await hotspot.gate(.close).open()
        await fixture.ticks.arrival()
        #expect(fixture.model.phase == .restoring)
        fixture.model.cancel()
        await fixture.ticks.open()
        await fixture.model.settle()
        #expect(fixture.report?.left == .unknown && fixture.report?.original == .unknown && fixture.report?.internet == .unknown)
        #expect(!fixture.model.canQuit)
    }

    // MARK: Leaving and restoring

    @Test func oldAddressAfterClosingIsNotTheResult() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(returned: nil)
        await hotspot.gate(.close).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.close).arrival()
        await fixture.network.show(.home, after: Array(repeating: .card, count: 20) + [.off, .noAddress])
        await hotspot.gate(.close).open()
        await fixture.model.settle()
        #expect(fixture.report?.left == .yes && fixture.report?.original == .likely)
    }

    // One good reading between others proves nothing.
    @Test func changingNetworkHasNoResult() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(returned: nil)
        await hotspot.gate(.close).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.close).arrival()
        await fixture.network.alternate([.home, .home, .card])
        await hotspot.gate(.close).open()
        await fixture.model.settle()
        #expect(fixture.report?.left == .unknown && fixture.report?.original == .unknown)
    }

    @Test func failedReturnStopsAndCanBeCheckedAgain() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(returned: .card)
        await fixture.run(hotspot)
        #expect(fixture.report?.left == .no && fixture.report?.original == .stillOnCard)
        #expect(fixture.report?.internet == .unknown) // the card offers no internet, whatever the system says
        #expect(fixture.report?.manualSteps.isEmpty == false)
        await fixture.network.show(.home) // the user chose it in the Wi-Fi menu
        fixture.model.recheck()
        await fixture.model.settle()
        #expect(fixture.report?.original == .likely)
        #expect(await hotspot.count(.open) == 1)
        #expect(await hotspot.count(.close) == 1)
    }

    @Test func checkingAgainAlsoRetriesAnUnconfirmedClosing() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(closures: [.unknown(.noReply), .stillOpen, .closed])
        await fixture.run(hotspot)
        #expect(fixture.report?.hotspot == .unknown)
        fixture.model.recheck()
        await fixture.model.settle()
        #expect(fixture.report?.hotspot == .stillOpen)
        fixture.model.recheck()
        await fixture.model.settle()
        #expect(fixture.report?.hotspot == .closed)
        fixture.model.recheck()
        await fixture.model.settle()
        #expect(await hotspot.count(.close) == 3) // not again once it is closed
    }

    // None of the three may stand in for another.
    @Test func resultsAreIndependent() async {
        let elsewhere = SwitchFixture(), first = elsewhere.hotspot(returned: .office)
        await elsewhere.run(first)
        #expect(elsewhere.report?.left == .yes && elsewhere.report?.original == .different && elsewhere.report?.internet == .reported)

        let offline = SwitchFixture(), second = offline.hotspot()
        await offline.network.report(network: false)
        await offline.run(second)
        #expect(offline.report?.left == .yes && offline.report?.original == .likely && offline.report?.internet == .unavailable)
    }

    @Test func wiFiThatWasOffIsLeftToTheUser() async {
        let fixture = SwitchFixture(.off), hotspot = fixture.hotspot(returned: .notJoined)
        await fixture.run(hotspot)
        #expect(fixture.report?.original == .wifiStillOn && !fixture.model.canQuit)
        await fixture.network.show(.off)
        fixture.model.recheck()
        await fixture.model.settle()
        #expect(fixture.report?.original == .confirmed)
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
    }

    // MARK: The marker

    @Test func likelyResultKeepsTheMarkerUntilTheUserFinishes() async {
        let fixture = SwitchFixture()
        await fixture.run(fixture.hotspot())
        #expect(await fixture.marker.read() == .joined && !fixture.model.canQuit)
        fixture.model.finish()
        await fixture.model.settle()
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
        #expect(fixture.model.phase == .idle)
    }

    @Test func markerThatCannotBeClearedIsSaid() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(failsClearing: true))
        await fixture.run(fixture.hotspot())
        fixture.model.finish()
        await fixture.model.settle()
        #expect(fixture.report != nil && fixture.model.markerRemains && !fixture.model.canQuit)
        await fixture.marker.set(failsClearing: false)
        fixture.model.finish()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && !fixture.model.markerRemains)
    }

    @Test func startAfterAnInterruptedSwitchChecksAndAsks() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined))
        fixture.model.load()
        await fixture.model.settle()
        #expect(fixture.report == SwitchReport(ending: .lastTime, hotspot: nil, left: .yes, original: .unknown, internet: .reported))
        #expect(!fixture.model.canQuit && fixture.model.isPresented)
        let hotspot = fixture.hotspot()
        await fixture.offer(hotspot) // the old one has to be settled first
        fixture.model.start()
        await fixture.model.settle()
        #expect(await hotspot.events.isEmpty)
        #expect(fixture.report?.ending == .lastTime)
        fixture.model.finish()
        await fixture.model.settle()
        await fixture.offer(hotspot)
        #expect(fixture.model.phase == .confirming([]))
    }

    @Test func damagedMarkerAlsoAsks() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.unclear))
        fixture.model.load()
        await fixture.model.settle()
        #expect(fixture.report?.ending == .lastTime && fixture.report?.original == .unknown && !fixture.model.canQuit)
    }

    // Also when a switch is offered before the start page has loaded.
    @Test func earlierMarkerComesBeforeANewSwitch() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined))
        await fixture.offer(fixture.hotspot())
        #expect(fixture.report?.ending == .lastTime)
    }

    @Test func normalStartDoesNotLookAtTheNetwork() async {
        let fixture = SwitchFixture()
        fixture.model.load()
        fixture.model.load()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && !fixture.model.isPresented)
        #expect(await fixture.network.reads == 0)
        #expect(await fixture.network.pathQuestions == 0)
    }

    @Test func laterHidesTheReminderAndKeepsTheMarker() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined))
        fixture.model.load()
        await fixture.model.settle()
        fixture.model.later()
        #expect(!fixture.model.isPresented && !fixture.model.canQuit)
        #expect(await fixture.marker.read() == .joined)
        fixture.model.show()
        #expect(fixture.model.isPresented)
    }

    // MARK: Quitting and the clipboard

    @Test func quittingStopsTheTransferClosesTheHotspotAndKeepsTheMarker() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.gate(.use).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.use).arrival()
        await fixture.model.endForQuit()
        #expect(await hotspot.events == [.open, .check, .use, .close])
        #expect(await fixture.marker.read() == .joined)
        #expect(fixture.report == nil) // no waiting for the network
    }

    @Test func copiedPhraseDoesNotOutliveItsUse() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.gate(.check).close()
        await hotspot.gate(.use).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.check).arrival()
        fixture.model.login.copyPhrase()
        fixture.model.login.toggleReveal()
        #expect(fixture.pasteboard.text == SyntheticHotspot.phrase)
        await hotspot.gate(.check).open()
        await hotspot.gate(.use).arrival()
        #expect(fixture.pasteboard.text == nil && !fixture.model.login.isRevealed)
        fixture.model.login.copyPhrase()
        await fixture.model.endForQuit()
        #expect(fixture.pasteboard.text == nil)
    }

    @Test func appAsksBeforeQuittingAndKeepsRunningWithoutItsWindow() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined)), quitter = AppQuitter()
        quitter.model = AppModel(.standard, library: StubLibrary())
        quitter.network = fixture.model
        var questions = 0
        quitter.confirmsQuitting = { questions += 1; return false }
        #expect(quitter.applicationShouldTerminateAfterLastWindowClosed(.shared))
        fixture.model.load()
        await fixture.model.settle()
        #expect(quitter.applicationShouldTerminate(.shared) == .terminateCancel)
        #expect(questions == 1)
        #expect(!quitter.applicationShouldTerminateAfterLastWindowClosed(.shared))
    }
}
