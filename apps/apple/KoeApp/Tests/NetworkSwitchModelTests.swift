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
        await fixture.settle()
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

    @Test(arguments: [(WiFiReading.missing, SwitchRefusal.noAdapter), (.several, .severalAdapters), (.noAddress, .unsettled),
                      (.unreadable, .unsettled)])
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
        await fixture.settle()
        #expect(fixture.report?.original == .likely)
    }

    @Test func withoutTheHotspotLoginNothingStarts() async {
        let fixture = SwitchFixture(hasLogin: false), hotspot = fixture.hotspot()
        await fixture.run(hotspot)
        #expect(await hotspot.events.isEmpty)
        #expect(fixture.model.login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await fixture.model.login.settle()
        fixture.model.start()
        await fixture.settle()
        #expect(fixture.report?.ending == .done)
    }

    @Test func loginIsAskedForOnlyWhenItIsNotStored() async {
        let begun = Beginnings()
        let known = SwitchFixture()
        known.model.prepareLogin(for: SyntheticHotspot.account) { begun.count += 1 }
        #expect(!known.model.canOffer) // one at a time
        await known.settle()
        #expect(begun.count == 1 && known.model.phase == .idle && known.model.canOffer)

        let new = SwitchFixture(hasLogin: false)
        new.model.prepareLogin(for: SyntheticHotspot.account) { begun.count += 1 }
        await new.settle()
        #expect(begun.count == 1 && new.model.phase == .enteringLogin && new.model.isPresented && new.model.canQuit)
        new.model.useLogin() // nothing was entered
        #expect(begun.count == 1 && new.model.phase == .enteringLogin)
        #expect(new.model.login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await new.model.login.settle()
        #expect(begun.count == 1)
        new.model.useLogin()
        #expect(begun.count == 2 && new.model.phase == .idle)
        #expect(await new.network.reads == 0)
    }

    // MARK: Entering the login again

    private func enterNew(_ login: HotspotLoginModel) {
        login.edit()
        #expect(login.save(name: SyntheticHotspot.newName, phrase: SyntheticHotspot.newPhrase) == nil)
    }

    @Test func loginCanBeReplacedBeforeTheSwitch() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(), login = fixture.model.login
        await fixture.offer(hotspot)
        login.edit()
        fixture.model.start() // the form is open
        #expect(fixture.model.phase == .confirming([]))
        await fixture.store.hold(.write)
        enterNew(login)
        fixture.model.start() // the keychain has not answered
        #expect(fixture.model.phase == .confirming([]))
        await fixture.store.release()
        await login.settle()
        #expect(login.name == SyntheticHotspot.newName && fixture.model.phase == .confirming([]))
        #expect(await hotspot.events.isEmpty)
        fixture.model.start()
        await fixture.settle()
        #expect(fixture.report?.ending == .done && !fixture.model.mayLoginBeWrong)
    }

    @Test(arguments: [StubHotspot.Event.open, .check, .use, .close])
    func loginIsLockedDuringTheSwitch(step: StubHotspot.Event) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(), login = fixture.model.login
        await hotspot.gate(step).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(step).arrival()
        #expect(login.lock == .switching)
        login.edit()
        #expect(!login.isEditing)
        await hotspot.gate(step).open()
        await fixture.settle()
        #expect(login.lock == nil)
    }

    // A wrong password shows only in the Wi-Fi menu. All koe sees is that the Mac never came.
    @Test func failedJoiningLeadsToTheLogin() async {
        let fixture = SwitchFixture(joinLimit: 3), login = fixture.model.login
        await fixture.run(fixture.hotspot(joined: nil))
        #expect(fixture.report?.ending == .notJoined && fixture.model.mayLoginBeWrong)
        #expect(login.isUsable && login.name == SyntheticHotspot.name) // nothing was cleared
        enterNew(login)
        await login.settle()
        #expect(login.name == SyntheticHotspot.newName && fixture.model.mayLoginBeWrong)
        fixture.model.finish()
        await fixture.settle()
        #expect(!fixture.model.mayLoginBeWrong && login.notice == nil)
    }

    @Test func cancelledJoiningLeadsToTheLogin() async {
        let fixture = SwitchFixture(), login = fixture.model.login
        await fixture.join(fixture.hotspot(joined: nil))
        #expect(login.lock == .switching && !fixture.model.mayLoginBeWrong)
        fixture.model.cancel()
        await fixture.ticks.open()
        await fixture.settle()
        #expect(fixture.report?.ending == .cancelled && fixture.model.mayLoginBeWrong)
        login.edit()
        #expect(login.isEditing)
    }

    @Test func loginIsNotBlamedForOtherFailures() async {
        for hotspot in [{ $0.hotspot(refusal: StubHotspot.Refused()) }, { $0.hotspot(answers: [.over(.expired)]) },
                        { $0.hotspot(answers: [.over(.hotspotLost)]) }]
            as [@MainActor (SwitchFixture) -> StubHotspot] {
            let fixture = SwitchFixture()
            await fixture.run(hotspot(fixture))
            #expect(fixture.report != nil && !fixture.model.mayLoginBeWrong)
        }
        let earlier = SwitchFixture(marker: MemorySwitchMarker(.joined))
        earlier.model.load()
        await earlier.settle()
        #expect(earlier.report?.ending == .lastTime && !earlier.model.mayLoginBeWrong)
    }

    /// The Mac had reached the card, so the login was right.
    @Test func loginIsNotBlamedWhenTheTransferIsCancelled() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.gate(.use).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.use).arrival()
        fixture.model.cancel()
        await hotspot.gate(.use).open()
        await fixture.settle()
        #expect(fixture.report?.ending == .cancelled && !fixture.model.mayLoginBeWrong)
    }

    // The settings and the switch share one login, and the switch goes first.
    @Test func settingsShowOnlyTheLoginOfTheConnectedCard() async {
        let fixture = SwitchFixture(joinLimit: 3), model = fixture.model
        let other = await CardFixture(cards: [Synthetic.second])
        #expect(!model.canLoadLogin(of: other.model) && !model.hasLogin(of: other.model)) // not connected
        await other.pair(key: Synthetic.otherKey)
        await fixture.offer(fixture.hotspot(joined: nil))
        #expect(!model.canLoadLogin(of: other.model))
        model.loadLogin(of: other.model)
        await fixture.settle()
        #expect(model.login.name == SyntheticHotspot.name)
        model.start()
        await fixture.settle()
        #expect(model.mayLoginBeWrong && model.canLoadLogin(of: other.model))
        model.loadLogin(of: other.model)
        await fixture.settle()
        #expect(model.hasLogin(of: other.model) && model.login.state == .missing)
        #expect(!model.mayLoginBeWrong) // that was about the other card
        enterNew(model.login)
        await model.login.settle()
        #expect(model.login.name == SyntheticHotspot.newName)
        let first = try? await fixture.store.read(.hotspot, account: SyntheticHotspot.account).flatMap(HotspotLogin.from)
        #expect(first?.name == SyntheticHotspot.name)
    }

    @Test func leavingTheSettingsKeepsTheFormOfTheSwitch() async {
        let fixture = SwitchFixture(), model = fixture.model
        await fixture.offer(fixture.hotspot())
        model.login.edit()
        model.leaveLogin()
        #expect(model.login.isEditing)
        model.cancel()
        #expect(!model.login.isEditing)
        model.login.edit()
        model.leaveLogin()
        #expect(!model.login.isEditing && model.login.notice == nil)
    }

    @Test(arguments: [("receiving", HotspotLoginLock.transferring), ("stopping", .transferring), ("wifi-approving", .transferring),
                      ("wifi-switching", nil), ("failed", nil), ("completed", nil)] as [(String, HotspotLoginLock?)])
    func downloadLocksTheLoginWhileItRuns(name: String, lock: HotspotLoginLock?) throws {
        let arguments = ["koe", "--demo=connect", "--download=" + name]
        let app = AppModel(arguments: arguments, place: try TestFolder().place)
        let network = NetworkSwitchModel.from(arguments: arguments, app: app)
        #expect(network.login.lock == lock && network.isDemo)
    }

    // Ending the connection takes time, and the card has already answered.
    @Test func quittingWhileTheConnectionEndsSaysThatTheHotspotIsClosed() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(canClose: false)
        await hotspot.ending.close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.ending.arrival()
        #expect(!fixture.model.canQuit && fixture.model.quitNotice == .alreadyClosed)
        await hotspot.ending.open()
        await fixture.settle()
        #expect(fixture.report?.hotspot == .closed)
    }

    @Test func loginThatIsNotEnteredBeginsNothing() async {
        let begun = Beginnings()
        let fixture = SwitchFixture(hasLogin: false)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) { begun.count += 1 }
        fixture.model.cancel() // before anything is shown
        #expect(fixture.model.canOffer)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) { begun.count += 1 } // at once again
        await fixture.settle()
        #expect(fixture.model.phase == .enteringLogin)
        fixture.model.cancel()
        #expect(fixture.model.phase == .idle && fixture.model.canOffer)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) { begun.count += 1 }
        await fixture.settle()
        await fixture.endForQuit()
        #expect(fixture.model.phase == .idle && begun.count == 0)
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
        await fixture.settle()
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
        await fixture.settle()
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
        await fixture.settle()
        #expect(fixture.report?.ending == .done)
    }

    // The reply may arrive while the user stops the transfer.
    @Test func lateReplyDoesNotUndoTheCancelling() async {
        let fixture = SwitchFixture(), hotspot = LateHotspot(fixture.network)
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        await fixture.settle()
        fixture.model.start()
        #expect(await hotspot.beforeReply.isReached())
        fixture.model.cancel()
        await hotspot.beforeReply.open()
        #expect(await hotspot.afterReply.isReached())
        #expect(fixture.model.phase == .closing)
        await hotspot.afterReply.open()
        await fixture.settle()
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

    // It may be another network of the user. A new address does not start it all over again.
    // Nor does another kind of failure.
    @Test(arguments: [[CardCheck.unreachable], [.refused], [.timedOut], [.notOverWiFi], [.refused, .timedOut, .notOverWiFi, .unreachable]])
    func unansweredChecksEndByThemselves(answers: [CardCheck]) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(joined: nil, answers: answers)
        await hotspot.gate(.open).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.open).arrival()
        await fixture.network.show(.similarHome, after: Array(repeating: .card, count: 50) + [.notJoined])
        await hotspot.gate(.open).open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .check, .check, .check, .close])
        #expect(fixture.report?.ending == .notJoined)
    }

    @Test func userCanAskAfterUnansweredChecks() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(answers: [.unreachable, .timedOut, .refused, .reachable])
        let check = hotspot.gate(.check)
        await check.close()
        await fixture.offer(hotspot)
        fixture.model.start()
        for _ in 1...3 {
            await fixture.ticks.open()
            await check.arrival()
            await fixture.ticks.close()
            await check.open()
            await fixture.ticks.arrival()
            await check.close()
        }
        #expect(fixture.model.phase == .joining(.refused))
        fixture.model.checkNow()
        await check.open()
        await fixture.ticks.open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .check, .check, .check, .check, .use, .close])
    }

    // Only the gateway was read late, or not at all for a moment: that is no other network.
    @Test func lateGatewayDoesNotRepeatARefusedCheck() async {
        let complete = WiFiReading.joined("192.168.0.50", gateway: "192.168.0.1")
        let without = [WiFiReading](repeating: .card, count: 6), with = [WiFiReading](repeating: complete, count: 6)
        let passing: [WiFiReading] = without + with + without
        func events(endingAt reading: WiFiReading) async -> [StubHotspot.Event] {
            let fixture = SwitchFixture(), hotspot = fixture.hotspot(joined: nil, answers: [.localNetworkDenied])
            await hotspot.gate(.open).close()
            await fixture.offer(hotspot)
            fixture.model.start()
            await hotspot.gate(.open).arrival()
            await fixture.network.show(reading, after: passing)
            await hotspot.gate(.open).open()
            await fixture.settle()
            return await hotspot.events
        }
        #expect(await events(endingAt: complete) == [.open, .check, .close])
        #expect(await events(endingAt: .similarHome) == [.open, .check, .check, .close]) // another address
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
        await fixture.settle()
        #expect(fixture.report?.ending == .done)
    }

    // At home in the card's range the addresses prove nothing, also after they changed.
    @Test func similarNetworkIsNotContactedUntilTheUserAsks() async {
        let still = SwitchFixture(.similarHome), untouched = still.hotspot(joined: nil, returned: nil)
        await still.run(untouched)
        #expect(await untouched.events == [.open, .close])
        #expect(still.report?.left == .unknown && still.report?.original == .unknown)

        let moved = SwitchFixture(.similarHome), joined = moved.hotspot(returned: .similarHome)
        await moved.run(joined)
        #expect(await joined.events == [.open, .close])

        let asked = SwitchFixture(.similarHome), same = asked.hotspot(joined: nil, returned: nil)
        await asked.join(same)
        #expect(asked.model.phase == .joining(.similarRange))
        asked.model.checkNow()
        await asked.ticks.open()
        await asked.settle()
        #expect(await same.count(.use) == 1)
        #expect(asked.report?.original == .unknown) // and not "likely"
    }

    // Wi-Fi drops for a moment and the system goes back home.
    @Test func similarNetworkThatDroppedAndCameBackIsNotContacted() async {
        let fixture = SwitchFixture(.similarHome), hotspot = fixture.hotspot(joined: nil, returned: nil)
        await hotspot.gate(.open).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.open).arrival()
        await fixture.network.show(.similarHome, after: [.off, .off, .notJoined, .noAddress])
        await hotspot.gate(.open).open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .close])
    }

    // Turning Wi-Fi on may bring the Mac into a home network that koe has never seen, and a
    // network in the card's range with another gateway is in that range all the same.
    @Test(arguments: [WiFiReading.off, .notJoined, .joined("192.168.0.20", gateway: "192.168.0.254")])
    func networkThatMayBeTheUsersOwnIsNotContacted(before: WiFiReading) async {
        let fixture = SwitchFixture(before), hotspot = fixture.hotspot(joined: .similarHome, returned: before)
        await fixture.join(hotspot)
        #expect(fixture.model.phase == .joining(.similarRange))
        await fixture.ticks.open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .close])
    }

    // The button may be pressed before the card has given an address.
    @Test func requestToCheckIsKeptUntilThereIsAnAddress() async {
        let fixture = SwitchFixture(.similarHome), hotspot = fixture.hotspot(joined: .noAddress, returned: nil)
        await fixture.join(hotspot)
        #expect(fixture.model.phase == .joining(.noAddress))
        fixture.model.checkNow()
        await fixture.network.show(.card, after: [.noAddress, .noAddress])
        await fixture.ticks.open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .check, .use, .close])
    }

    // The gateway may be read later than the address.
    @Test func requestToCheckIsKeptWhenTheGatewayAppears() async {
        let fixture = SwitchFixture(.off), hotspot = fixture.hotspot(joined: .joined("192.168.0.20", gateway: nil), returned: .off)
        await fixture.join(hotspot)
        fixture.model.checkNow()
        await fixture.network.show(.similarHome) // the same address
        await fixture.ticks.open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .check, .use, .close])
    }

    // "I have joined" was said about the network of that moment, or about none at all. Later
    // the system may go home by itself.
    @Test(arguments: [(WiFiReading.card, []), (.card, [.notJoined, .noAddress]), (.noAddress, [.notJoined]), (.notJoined, [.noAddress]),
                      (.off, [.notJoined, .noAddress]), (.office, [])] as [(WiFiReading, [WiFiReading])])
    func requestToCheckEndsWithTheNetwork(joined: WiFiReading, passing: [WiFiReading]) async {
        let fixture = SwitchFixture(.off), hotspot = fixture.hotspot(joined: joined, returned: .off)
        await fixture.join(hotspot)
        fixture.model.checkNow()
        await fixture.network.show(.similarHome, after: passing)
        await fixture.ticks.open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .close])
    }

    @Test func oneRequestAllowsOneCheck() async {
        let fixture = SwitchFixture(.similarHome), hotspot = fixture.hotspot(answers: [.unreachable])
        await fixture.join(hotspot)
        fixture.model.checkNow()
        await fixture.ticks.open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .check, .close])
    }

    // Ethernet or a VPN coming and going says nothing about the other side of the Wi-Fi.
    /// The Mac is on the card's hotspot while Ethernet or a VPN comes and goes every second.
    @Test func otherConnectionsDoNotKeepTheCheckWaiting() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(joined: nil)
        await hotspot.gate(.open).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.open).arrival()
        let busy = WiFiReading.joined("192.168.0.50", gateway: nil, other: true, vpn: true)
        await fixture.network.alternate([.card, busy])
        await hotspot.gate(.open).open()
        await fixture.settle()
        #expect(await hotspot.events == [.open, .check, .use, .close])
    }

    @Test(arguments: [(WiFiReading.off, JoinStatus.wifiOff), (.noAddress, .noAddress), (.several, .cannotTell), (.unreadable, .cannotTell),
                      (.office, .waiting)])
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
        await fixture.settle()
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
        await fixture.settle()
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
        await fixture.settle()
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
        await fixture.settle()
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
        await fixture.settle()
        #expect(await hotspot.events.isEmpty)
        #expect(fixture.model.phase == .idle)
        await fixture.run(hotspot) // and does not stop the next one
        #expect(fixture.report?.ending == .done)
    }

    @Test func withdrawnLoginDoesNotTakeTheNextOneAlong() async {
        let fixture = SwitchFixture(hasLogin: false), first = Beginnings(), second = Beginnings()
        await fixture.store.hold(.read)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) { first.count += 1 }
        #expect(fixture.model.isPreparingLogin)
        while await fixture.store.waiting == 0, !Task.isCancelled { await Task.yield() } // being read
        fixture.model.withdrawLogin()
        #expect(!fixture.model.isPreparingLogin && fixture.model.canOffer)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) { second.count += 1 }
        await fixture.store.release()
        await fixture.settle()
        #expect(fixture.model.phase == .enteringLogin && fixture.model.isPreparingLogin)
        #expect(fixture.model.login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await fixture.model.login.settle()
        fixture.model.useLogin()
        #expect(first.count == 0 && second.count == 1 && !fixture.model.isPreparingLogin)
    }

    @Test func withdrawingTheLoginLeavesASwitchAlone() async {
        let fixture = SwitchFixture(), hotspot = UnusedHotspot()
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        fixture.model.withdrawLogin() // offered, and nothing is shown yet
        await fixture.settle()
        fixture.model.withdrawLogin()
        #expect(fixture.model.phase == .confirming([]) && hotspot.count == 0)

        // An earlier switch is found before the login is read.
        let earlier = SwitchFixture(marker: MemorySwitchMarker(.joined)), begun = Beginnings()
        await earlier.ticks.close()
        earlier.model.prepareLogin(for: SyntheticHotspot.account) { begun.count += 1 }
        await earlier.ticks.arrival()
        earlier.model.withdrawLogin()
        #expect(earlier.model.phase == .restoring)
        await earlier.ticks.open()
        await earlier.settle()
        #expect(earlier.report?.ending == .lastTime && earlier.report?.left == .yes && begun.count == 0)
    }

    // The user is gone already, so there is nobody to read why it was not begun.
    @Test func cancellingWhileTheRecordFailsNeedsNoAnswer() async {
        let saving = Gate(closed: true), hotspot = UnusedHotspot()
        let fixture = SwitchFixture(marker: MemorySwitchMarker(failsSaving: true, beforeSaving: { await saving.pass() }))
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        await fixture.settle()
        fixture.model.start()
        await saving.arrival()
        fixture.model.cancel()
        await saving.open()
        await fixture.settle()
        #expect(fixture.model.phase == .idle && hotspot.count == 1)
        #expect(fixture.model.canQuit && fixture.model.canOffer)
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
        await fixture.settle()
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
        await fixture.settle()
        #expect(first.count == 1 && fixture.model.phase == .idle && fixture.model.canOffer)

        let asked = UnusedHotspot()
        fixture.model.offer(asked, account: SyntheticHotspot.account)
        await fixture.settle()
        #expect(fixture.model.phase == .confirming([]))
        fixture.model.cancel()
        #expect(asked.count == 1)

        let quitting = UnusedHotspot()
        fixture.model.offer(quitting, account: SyntheticHotspot.account)
        await fixture.settle()
        await fixture.endForQuit()
        #expect(quitting.count == 1 && !fixture.model.canOffer)
    }

    @Test func earlierSwitchTurnsANewOneAway() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined)), hotspot = UnusedHotspot()
        fixture.model.offer(hotspot, account: SyntheticHotspot.account)
        await fixture.settle()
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
        await fixture.settle()
        #expect(fixture.report?.left == .unknown && fixture.report?.original == .unknown && fixture.report?.internet == .unknown)
        #expect(!fixture.model.canQuit)
    }

    // The network was already judged, and only the last answer is missing.
    @Test func cancellingTooLateDoesNotStopTheNextCheck() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.network.question.close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await fixture.network.question.arrival()
        #expect(fixture.model.phase == .restoring)
        fixture.model.cancel()
        await fixture.network.question.open()
        await fixture.settle()
        #expect(fixture.report?.original == .likely)
        fixture.model.recheck()
        await fixture.settle()
        #expect(fixture.report?.original == .likely && fixture.report?.left == .yes)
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
        await fixture.settle()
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
        await fixture.settle()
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
        await fixture.settle()
        #expect(fixture.report?.original == .likely)
        #expect(await hotspot.count(.open) == 1)
        #expect(await hotspot.count(.close) == 1)
    }

    @Test func checkingAgainAlsoRetriesAnUnconfirmedClosing() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(closures: [.unknown(.noReply), .stillOpen, .closed])
        await fixture.run(hotspot)
        #expect(fixture.report?.hotspot == .unknown)
        fixture.model.recheck()
        await fixture.settle()
        #expect(fixture.report?.hotspot == .stillOpen)
        fixture.model.recheck()
        await fixture.settle()
        #expect(fixture.report?.hotspot == .closed)
        fixture.model.recheck()
        await fixture.settle()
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
        await fixture.settle()
        #expect(fixture.report?.original == .confirmed)
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
    }

    // MARK: The marker

    // The network is as before, but the card's hotspot may still be open.
    @Test(arguments: [WiFiReading.off, .notJoined], [HotspotClosure.stillOpen, .unknown(.noReply)])
    func unconfirmedClosingKeepsTheMarker(before: WiFiReading, closure: HotspotClosure) async {
        let fixture = SwitchFixture(before), hotspot = fixture.hotspot(returned: before, closures: [closure, closure, .closed])
        await fixture.run(hotspot)
        #expect(fixture.report?.original == .confirmed && fixture.report?.needsAttention == true)
        #expect(await fixture.marker.read() != nil && !fixture.model.canQuit)
        fixture.model.recheck()
        await fixture.settle()
        #expect(await fixture.marker.read() != nil && !fixture.model.canQuit)
        fixture.model.recheck() // now the card confirms
        await fixture.settle()
        #expect(fixture.report?.needsAttention == false)
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
    }

    // After a restart nobody knows about the hotspot, whatever Wi-Fi looks like.
    @Test(arguments: [(OriginalKind.off, WiFiReading.off), (.notJoined, .notJoined)])
    func restartKeepsTheMarkerUntilTheUserFinishes(kind: OriginalKind, now: WiFiReading) async {
        let fixture = SwitchFixture(now, marker: MemorySwitchMarker(kind))
        fixture.model.load()
        await fixture.settle()
        #expect(fixture.report?.original == .confirmed && fixture.report?.hotspot == nil)
        #expect(await fixture.marker.read() == kind && !fixture.model.canQuit)
        fixture.model.finish()
        await fixture.settle()
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
    }

    // Wi-Fi was off, and a failed reading must not pass for "off again".
    @Test func failedReadingKeepsTheMarker() async {
        let fixture = SwitchFixture(.unreadable, marker: MemorySwitchMarker(.off))
        fixture.model.load()
        await fixture.settle()
        #expect(fixture.report == SwitchReport(ending: .lastTime, hotspot: nil, left: .unknown, original: .unknown, internet: .unknown))
        #expect(await fixture.marker.read() == .off)
        #expect(!fixture.model.canQuit)
    }

    @Test func likelyResultKeepsTheMarkerUntilTheUserFinishes() async {
        let fixture = SwitchFixture()
        await fixture.run(fixture.hotspot())
        #expect(await fixture.marker.read() == .joined && !fixture.model.canQuit)
        fixture.model.finish()
        await fixture.settle()
        #expect(await fixture.marker.read() == nil && fixture.model.canQuit)
        #expect(fixture.model.phase == .idle)
    }

    @Test func markerThatCannotBeClearedIsSaid() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(failsClearing: true))
        await fixture.run(fixture.hotspot())
        fixture.model.finish()
        await fixture.settle()
        #expect(fixture.report != nil && fixture.model.markerRemains && !fixture.model.canQuit)
        await fixture.marker.set(failsClearing: false)
        fixture.model.finish()
        await fixture.settle()
        #expect(fixture.model.phase == .idle && !fixture.model.markerRemains)
    }

    @Test func startAfterAnInterruptedSwitchChecksAndAsks() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined))
        fixture.model.load()
        await fixture.settle()
        #expect(fixture.report == SwitchReport(ending: .lastTime, hotspot: nil, left: .yes, original: .unknown, internet: .reported))
        #expect(!fixture.model.canQuit && fixture.model.isPresented)
        let hotspot = fixture.hotspot()
        await fixture.offer(hotspot) // the old one has to be settled first
        fixture.model.start()
        await fixture.settle()
        #expect(await hotspot.events.isEmpty)
        #expect(fixture.report?.ending == .lastTime)
        fixture.model.finish()
        await fixture.settle()
        await fixture.offer(hotspot)
        #expect(fixture.model.phase == .confirming([]))
    }

    @Test func damagedMarkerAlsoAsks() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.unclear))
        fixture.model.load()
        await fixture.settle()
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
        await fixture.settle()
        #expect(fixture.model.phase == .idle && !fixture.model.isPresented)
        #expect(await fixture.network.reads == 0)
        #expect(await fixture.network.pathQuestions == 0)
    }

    @Test func laterHidesTheReminderAndKeepsTheMarker() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined))
        fixture.model.load()
        await fixture.settle()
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
        #expect(fixture.model.quitNotice == .stopsAndCloses)
        await fixture.endForQuit()
        #expect(await hotspot.events == [.open, .check, .use, .close])
        #expect(await fixture.marker.read() == .joined)
        #expect(fixture.report == nil) // no waiting for the network
    }

    // The question before quitting may only promise what then happens.
    @Test(arguments: [HotspotClosure.stillOpen, .unknown(.noReply)])
    func quittingAsksAnUnconfirmedHotspotToCloseAgain(closure: HotspotClosure) async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(closures: [closure, .closed])
        await fixture.run(hotspot)
        #expect(fixture.model.quitNotice == .closesAgain)
        await fixture.endForQuit()
        #expect(await hotspot.count(.close) == 2)
        #expect(await fixture.marker.read() == .joined)
    }

    @Test func quittingDuringARepeatedClosingDoesNotAskOnceMore() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(closures: [.stillOpen])
        await fixture.run(hotspot)
        await hotspot.gate(.close).close()
        fixture.model.recheck()
        await hotspot.gate(.close).arrival()
        async let end: Void = fixture.endForQuit()
        while !fixture.model.isQuitting, !Task.isCancelled { await Task.yield() }
        await hotspot.gate(.close).open()
        await end
        #expect(await hotspot.count(.close) == 2)
    }

    @Test func quittingLeavesAClosedHotspotAlone() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await fixture.run(hotspot)
        #expect(fixture.model.quitNotice == .alreadyClosed)
        await fixture.endForQuit()
        #expect(await hotspot.count(.close) == 1)
    }

    // The connection that could close it is gone.
    @Test(arguments: [HotspotClosure.stillOpen, .unknown(.connectionLost)])
    func quittingWithoutAConnectionPromisesNoClosing(closure: HotspotClosure) async {
        let fixture = SwitchFixture()
        await fixture.run(fixture.hotspot(closures: [closure], canClose: false))
        #expect(!fixture.model.canQuit && fixture.model.quitNotice == .cannotClose)
        let closed = SwitchFixture()
        await closed.run(closed.hotspot(canClose: false)) // given up after the card confirmed
        #expect(closed.model.quitNotice == .alreadyClosed)
    }

    @Test func quittingDuringATransferWithoutAConnectionPromisesNoClosing() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(canClose: false)
        await hotspot.gate(.use).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.use).arrival()
        #expect(fixture.model.quitNotice == .cannotClose)
        await fixture.endForQuit()
    }

    // After a restart there is no connection to the card.
    @Test func quittingAfterAnInterruptedSwitchPromisesNothing() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined))
        fixture.model.load()
        await fixture.settle()
        #expect(!fixture.model.canQuit && fixture.model.quitNotice == .cannotClose)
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
        await fixture.endForQuit()
        #expect(fixture.pasteboard.text == nil)
    }

    @Test func appAsksBeforeQuittingAndKeepsRunningWithoutItsWindow() async {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(.joined)), quitter = AppQuitter()
        quitter.model = AppModel(.standard, library: StubLibrary())
        quitter.network = fixture.model
        var questions = 0
        quitter.confirmsQuitting = { questions += 1; return false }
        var openings = 0
        quitter.opensWindow = { openings += 1 }
        #expect(quitter.applicationShouldTerminateAfterLastWindowClosed(.shared))
        fixture.model.load()
        await fixture.settle()
        #expect(quitter.applicationShouldTerminate(.shared) == .terminateCancel)
        #expect(questions == 1)
        #expect(openings == 1) // the window may have been closed
        #expect(!quitter.applicationShouldTerminateAfterLastWindowClosed(.shared))
    }

    /// The other tests give their own pause. This is the one the app uses: cancelled, it has to
    /// end at once, every time.
    @Test func realPauseEndsWhenItIsCancelled() async {
        let pause = NetworkSwitchModel.realPause
        for round in 0..<100 {
            let waits = (0..<8).map { _ in Task { await pause(.seconds(3_600)) } }
            if round % 2 == 0 { await Task.yield() }
            for wait in waits { wait.cancel() }
            for wait in waits { await wait.value }
        }
        let start = ContinuousClock.now
        await pause(.milliseconds(20))
        #expect(ContinuousClock.now - start >= .milliseconds(20))
    }
}

/// How often something began that waits for the login.
@MainActor private final class Beginnings { var count = 0 }
