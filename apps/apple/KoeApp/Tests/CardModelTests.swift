import KoeSession
import Testing
@testable import KoeAppCore

@MainActor @Suite struct CardModelTests {
    // MARK: First use

    @Test func openingAndLoadingNeitherScansNorConnects() async {
        let fixture = await CardFixture(withTransport: false)
        #expect(fixture.model.transport == .missing && fixture.model.phase == .idle)
        fixture.model.scan() // not before the transport configuration exists
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle)
        #expect(await fixture.radio.scans == 0)
        #expect(await fixture.radio.connections == 0)
    }

    @Test func transportIsSavedOnlyInTheRightFormat() async throws {
        let fixture = await CardFixture(withTransport: false)
        #expect(!fixture.model.importTransport("not a configuration"))
        await fixture.model.settle()
        #expect(await fixture.store.writes == 0)
        #expect(fixture.model.transport == .missing)
        #expect(fixture.model.importTransport(Synthetic.transport))
        await fixture.model.settle()
        #expect(fixture.model.transport == .ready && fixture.model.notice == .transportSaved)
        #expect(try await CardVault(store: fixture.store).transport()?.text == Synthetic.transport)
        #expect(await fixture.radio.scans == 0)
    }

    @Test func transportThatCannotBeWrittenStaysMissing() async {
        let fixture = await CardFixture(withTransport: false)
        await fixture.store.set(failsWrites: true)
        fixture.model.importTransport(Synthetic.transport)
        await fixture.model.settle()
        #expect(fixture.model.transport == .missing && fixture.model.notice == .transportNotSaved)
    }

    // MARK: Pairing

    @Test func wrongFormatSendsNothing() async {
        let fixture = await CardFixture()
        await fixture.scan()
        await fixture.connect()
        #expect(fixture.model.phase == .enteringKey)
        #expect(!fixture.model.submitKey("123"))
        await fixture.model.settle()
        #expect(fixture.model.phase == .enteringKey)
        #expect(await fixture.radio.connections == 0)
        #expect(fixture.model.savedCards.isEmpty)
    }

    @Test func keyIsSavedAfterAuthenticationAndUsedNextTime() async throws {
        let fixture = await CardFixture()
        await fixture.pair()
        #expect(fixture.model.connectedCard == ConnectedCard(name: "Get-Synthetic", firmware: "0.2.5", serial: "SYNTHETIC-01"))
        #expect(fixture.model.notice == .keySaved)
        #expect(try await fixture.savedKey() == Synthetic.key)
        fixture.model.disconnect()
        await fixture.model.settle()
        #expect(fixture.model.connectedCard == nil && fixture.model.notice == .disconnected)
        #expect(await fixture.radio.openLinks == 0)

        // A new start of the App with the same stored items.
        let next = await CardFixture(store: fixture.store)
        #expect(next.model.phase == .idle) // no automatic scan or connection
        await next.scan()
        await next.connect()
        #expect(next.model.connectedCard != nil)
        #expect(next.model.notice == nil) // nothing was typed, so nothing was saved
    }

    @Test func rejectedKeyIsNotSavedAndCanBeCorrected() async throws {
        let fixture = await CardFixture()
        await fixture.pair(key: Synthetic.otherKey)
        #expect(fixture.model.phase == .problem(.wrongKey))
        #expect(try await fixture.savedKey() == nil)
        fixture.model.perform(.editKey)
        #expect(fixture.model.phase == .enteringKey)
        await fixture.submit(Synthetic.key)
        #expect(fixture.model.connectedCard != nil)
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    // A wrong transport configuration gives no readable answer. It must not be blamed on the key.
    @Test func wrongTransportIsNotReportedAsAWrongKey() async throws {
        let fixture = await CardFixture(withTransport: false)
        fixture.model.importTransport(Synthetic.otherTransport)
        await fixture.model.settle()
        await fixture.pair()
        #expect(fixture.model.phase == .problem(.timeout))
        #expect(try await fixture.savedKey() == nil)
    }

    @Test func authenticatedKeyThatCannotBeSavedStaysConnectedAndCanBeRetried() async throws {
        let fixture = await CardFixture()
        await fixture.store.set(failsWrites: true)
        await fixture.pair()
        #expect(fixture.model.connectedCard != nil)
        #expect(fixture.model.notice == .keyNotSaved)
        #expect(fixture.model.savedCards.isEmpty)
        await fixture.store.set(failsWrites: false)
        fixture.model.retrySave()
        await fixture.model.settle()
        #expect(fixture.model.notice == .keySaved)
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    @Test func eachCardHasItsOwnKey() async throws {
        let fixture = await CardFixture(cards: [Synthetic.card, Synthetic.second])
        for (card, key) in [(Synthetic.card, Synthetic.key), (Synthetic.second, Synthetic.otherKey)] {
            await fixture.scan()
            #expect(fixture.model.selected == nil) // two cards: the user chooses
            fixture.model.select(try #require(fixture.model.cards.first { $0.name == card.nearby.name }))
            await fixture.connect()
            await fixture.submit(key)
            #expect(fixture.model.connectedCard?.name == card.nearby.name)
            fixture.model.disconnect()
            await fixture.model.settle()
        }
        #expect(try await fixture.savedKey(Synthetic.card) == Synthetic.key)
        #expect(try await fixture.savedKey(Synthetic.second) == Synthetic.otherKey)
    }

    // The broadcast only helps to find a key; the verified serial number decides.
    @Test func savedKeyIsNotAcceptedForAnotherSerial() async throws {
        let fixture = await CardFixture()
        await fixture.pair()
        let impostor = DemoCard(name: "Get-Synthetic", prefix: 0x11, serial: "SYNTHETIC-99", key: Synthetic.key, transport: Synthetic.transport)
        let next = await CardFixture(cards: [impostor], store: fixture.store)
        await next.scan()
        await next.connect()
        #expect(next.model.phase == .problem(.differentCard))
        #expect(await next.radio.openLinks == 0)
        #expect(try await next.savedKey(impostor) == nil)
    }

    // MARK: Replacing a key

    private func pairedWithOutdatedKey() async -> CardFixture {
        let fixture = await CardFixture()
        await fixture.pair()
        // The card now has another key than the one that was saved.
        let changed = DemoCard(name: "Get-Synthetic", prefix: 0x11, serial: "SYNTHETIC-01", key: Synthetic.otherKey, transport: Synthetic.transport)
        return await CardFixture(cards: [changed], store: fixture.store)
    }

    @Test func replacementIsSavedOnlyAfterItWasAccepted() async throws {
        let fixture = await pairedWithOutdatedKey()
        let saved = try #require(fixture.model.savedCards.first)
        #expect(!fixture.model.replaceKey(of: saved, with: "123"))
        #expect(await fixture.radio.scans == 0)
        #expect(fixture.model.replaceKey(of: saved, with: String(repeating: "66", count: 16)))
        await fixture.model.settle()
        #expect(fixture.model.phase == .problem(.wrongKey) && fixture.model.notice == .oldKeyKept)
        #expect(try await fixture.savedKey() == Synthetic.key)
        #expect(fixture.model.replaceKey(of: saved, with: Synthetic.otherKey))
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil && fixture.model.notice == .keyReplaced)
        #expect(try await fixture.savedKey() == Synthetic.otherKey)
        #expect(fixture.model.savedCards.count == 1)
    }

    @Test func replacementThatCannotBeSavedLeavesTheOldKey() async throws {
        let fixture = await pairedWithOutdatedKey()
        await fixture.store.set(failsWrites: true)
        fixture.model.replaceKey(of: try #require(fixture.model.savedCards.first), with: Synthetic.otherKey)
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil && fixture.model.notice == .newKeyNotSaved)
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    @Test func replacementNeedsTheSameCardNearby() async throws {
        let fixture = await CardFixture()
        await fixture.pair()
        await fixture.radio.update { $0.cards = [Synthetic.second] }
        fixture.model.replaceKey(of: try #require(fixture.model.savedCards.first), with: Synthetic.otherKey)
        await fixture.model.settle()
        #expect(fixture.model.phase == .problem(.notFound) && fixture.model.notice == .oldKeyKept)
        #expect(await fixture.radio.connections == 1) // only the first pairing
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    // MARK: Cancelling

    @Test func cancellingAScanReturnsToTheStart() async {
        let fixture = await CardFixture()
        await fixture.radio.update { $0.delay = .seconds(600) }
        fixture.model.scan()
        #expect(fixture.model.phase == .scanning)
        #expect(await fixture.wait { await fixture.radio.scans == 1 })
        fixture.model.cancel()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && fixture.model.cards.isEmpty)
        await fixture.radio.update { $0.delay = .zero }
        await fixture.scan()
        #expect(fixture.model.phase == .choosing)
    }

    @Test func cancellingAConnectionReturnsToTheCardsAndSavesNothing() async throws {
        let fixture = await CardFixture()
        await fixture.scan()
        await fixture.connect()
        await fixture.radio.update { $0.delay = .seconds(600) }
        fixture.model.submitKey(Synthetic.key)
        #expect(fixture.model.phase == .connecting)
        #expect(await fixture.wait { await fixture.radio.attempts == 1 })
        fixture.model.cancel()
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing && fixture.model.selected?.name == "Get-Synthetic")
        #expect(try await fixture.savedKey() == nil)
        #expect(await fixture.radio.openLinks == 0)
        await fixture.radio.update { $0.delay = .zero }
        await fixture.connect()
        #expect(fixture.model.phase == .enteringKey) // the cancelled key was not kept
    }

    @Test func cancellingAReplacementKeepsTheOldKey() async throws {
        let fixture = await pairedWithOutdatedKey()
        await fixture.radio.update { $0.delay = .seconds(600) }
        fixture.model.replaceKey(of: try #require(fixture.model.savedCards.first), with: Synthetic.otherKey)
        #expect(await fixture.wait { await fixture.radio.scans == 1 })
        fixture.model.cancel()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && fixture.model.notice == .oldKeyKept)
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    // MARK: Problems

    @Test func scanProblemsAreToldApart() async {
        let fixture = await CardFixture()
        await fixture.radio.update { $0.availability = .poweredOff }
        await fixture.scan()
        #expect(fixture.model.phase == .problem(.bluetoothOff))
        await fixture.radio.update { $0.availability = .denied }
        fixture.model.perform(.scanAgain)
        await fixture.model.settle()
        #expect(fixture.model.phase == .problem(.permissionDenied))
        await fixture.radio.update { $0.availability = .available; $0.cards = [] }
        fixture.model.perform(.scanAgain)
        await fixture.model.settle()
        #expect(fixture.model.phase == .problem(.notFound))
        await fixture.radio.update { $0.cards = [Synthetic.card] }
        fixture.model.perform(.scanAgain)
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing)
    }

    @Test func connectionProblemsAreToldApartAndReconnectKeepsTheTypedKey() async throws {
        let fixture = await CardFixture()
        await fixture.scan()
        await fixture.connect()
        await fixture.radio.update { $0.connectFailure = .connectionFailed }
        await fixture.submit(Synthetic.key)
        #expect(fixture.model.phase == .problem(.notConnected))
        await fixture.radio.update { $0.connectFailure = .connectionTimeout }
        fixture.model.perform(.reconnect)
        await fixture.model.settle()
        #expect(fixture.model.phase == .problem(.timeout))
        #expect(try await fixture.savedKey() == nil)
        await fixture.radio.update { $0.connectFailure = nil }
        fixture.model.perform(.reconnect)
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil)
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    @Test func unverifiedFirmwareStopsBeforeAnyKeyIsAskedForOrSent() async {
        let card = DemoCard(name: "Get-New", prefix: 0x77, serial: "SYNTHETIC-03", key: Synthetic.key, transport: Synthetic.transport, firmware: [9, 9])
        let fixture = await CardFixture(cards: [card])
        await fixture.scan()
        await fixture.connect()
        #expect(fixture.model.phase == .problem(.unverifiedFirmware))
        #expect(await fixture.radio.connections == 0)
        fixture.model.perform(.chooseAnother)
        #expect(fixture.model.phase == .choosing)
    }

    @Test func unexpectedDisconnectIsReportedAndCanBeReconnected() async {
        let fixture = await CardFixture()
        await fixture.pair()
        await fixture.radio.dropLinks()
        #expect(await fixture.wait { fixture.model.phase == .problem(.interrupted) })
        fixture.model.perform(.reconnect)
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil)
        #expect(await fixture.radio.scans == 1) // the same card needs no new scan
    }

    @Test(arguments: [CardProblem.bluetoothOff, .permissionDenied])
    func losingBluetoothWhileConnectedIsReportedAndCanBeScannedAgain(problem: CardProblem) async {
        let fixture = await CardFixture()
        await fixture.pair()
        let isOff = problem == .bluetoothOff
        await fixture.radio.update { $0.availability = isOff ? .poweredOff : .denied }
        await fixture.radio.dropLinks(isOff ? .poweredOff : .permissionLost)
        #expect(await fixture.wait { fixture.model.phase == .problem(problem) })
        #expect(fixture.model.connectedCard == nil && fixture.model.notice == nil)
        #expect(fixture.model.phase.status == (isOff ? "蓝牙已关闭" : "koe 没有蓝牙权限"))
        #expect(problem.button == "打开设置")
        fixture.model.perform(.scanAgain) // still without Bluetooth
        await fixture.model.settle()
        #expect(fixture.model.phase == .problem(problem))
        await fixture.radio.update { $0.availability = .available }
        fixture.model.perform(.scanAgain)
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing)
        await fixture.connect()
        #expect(fixture.model.connectedCard != nil)
    }

    @Test func lockedKeychainIsReportedInsteadOfAskingForEverythingAgain() async {
        let paired = await CardFixture()
        await paired.pair()
        await paired.store.set(failsReads: true)
        let fixture = await CardFixture(store: paired.store)
        #expect(fixture.model.phase == .problem(.keychainUnreadable))
        #expect(fixture.model.transport == .unknown)
        await paired.store.set(failsReads: false)
        fixture.model.perform(.readAgain)
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && fixture.model.transport == .ready)
        #expect(fixture.model.savedCards.count == 1)
    }

    @Test func keychainThatFailsWhileConnectingCanBeReadAgain() async {
        let fixture = await CardFixture()
        await fixture.pair()
        fixture.model.disconnect()
        await fixture.store.set(failsReads: true)
        await fixture.connect()
        #expect(fixture.model.phase == .problem(.keychainUnreadable))
        await fixture.store.set(failsReads: false)
        fixture.model.perform(.readAgain)
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing && fixture.model.selected != nil)
    }

    @Test func interruptedScanCanBeStartedAgain() async {
        let fixture = await CardFixture()
        await fixture.radio.update { $0.scanFailure = .unavailable }
        await fixture.scan()
        #expect(fixture.model.phase == .problem(.scanNotStarted))
        await fixture.radio.update { $0.scanFailure = nil }
        fixture.model.perform(CardProblem.scanNotStarted.action)
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing)
        #expect(await fixture.radio.scans == 2)
    }

    // The scan that comes before connecting to a known card.
    @Test func interruptedScanBeforeAConnectionCanBeStartedAgain() async {
        let fixture = await CardFixture()
        await fixture.pair()
        fixture.model.disconnect()
        await fixture.radio.update { $0.scanFailure = .unavailable }
        await fixture.connect()
        #expect(fixture.model.phase == .problem(.scanNotStarted))
        await fixture.radio.update { $0.scanFailure = nil }
        fixture.model.perform(CardProblem.scanNotStarted.action)
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil)
    }

    @Test func conflictingBroadcastsAreNotComparedWithASavedCard() async {
        let id = Synthetic.card.advertisement.id
        let conflicting = DemoCard(id: id, name: "Get-Conflict", prefix: 0x66, serial: "SYNTHETIC-04", key: Synthetic.key, transport: Synthetic.transport)
        let fixture = await CardFixture(cards: [Synthetic.card, conflicting])
        await fixture.scan()
        #expect(fixture.model.phase == .problem(.unknown))
        await fixture.radio.update { $0.cards = [Synthetic.card] }
        fixture.model.perform(CardProblem.unknown.action)
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing)
    }

    @Test(arguments: [ConnectionIssue.bluetoothOff, .permissionDenied, .noDevice, .scanTimeout, .authenticationRejected,
                      .connectionTimeout, .connectionFailed, .interrupted, .invalidReply, .unverifiedFirmware,
                      .identityChanged, .identityConflict, .cryptoUnavailable])
    func everyConnectionProblemHasAWorkingStep(issue: ConnectionIssue) async {
        let fixture = await CardFixture()
        await fixture.scan()
        await fixture.connect()
        await fixture.radio.update { $0.connectFailure = issue }
        await fixture.submit(Synthetic.key)
        let problem = CardProblem(issue)
        #expect(fixture.model.phase == .problem(problem))
        await fixture.radio.update { $0.connectFailure = nil }
        // Beside the two links to System Settings the page offers a new scan.
        let opensSettings = problem == .bluetoothOff || problem == .permissionDenied
        fixture.model.perform(opensSettings ? .scanAgain : problem.action)
        await fixture.model.settle()
        switch problem.action {
        case .editKey: #expect(fixture.model.phase == .enteringKey)
        case .chooseAnother: #expect(fixture.model.phase == .choosing)
        default: #expect(fixture.model.connectedCard != nil)
        }
    }

    // MARK: Old results and new steps

    @Test(arguments: [false, true])
    func anotherCardCanBeConnectedAfterAnUnexpectedDisconnect(cancelsFirst: Bool) async throws {
        let fixture = await CardFixture(cards: [Synthetic.card, Synthetic.second])
        await fixture.scan()
        fixture.model.select(try #require(fixture.model.cards.first { $0.name == "Get-Synthetic" }))
        await fixture.connect()
        await fixture.submit(Synthetic.key)
        await fixture.radio.dropLinks()
        #expect(await fixture.wait { fixture.model.phase == .problem(.interrupted) })
        if cancelsFirst { fixture.model.cancel() }
        fixture.model.select(try #require(fixture.model.cards.first { $0.name == "Get-Second" }))
        await fixture.connect()
        await fixture.submit(Synthetic.otherKey)
        #expect(fixture.model.connectedCard?.name == "Get-Second")
        #expect(try await fixture.savedKey(Synthetic.card) == Synthetic.key)
        #expect(try await fixture.savedKey(Synthetic.second) == Synthetic.otherKey)
    }

    @Test func lateLossOfAnEndedConnectionIsIgnored() async {
        let fixture = await CardFixture()
        await fixture.pair()
        fixture.dropLinksBeforeTheModelHearsOfIt()
        fixture.model.disconnect()
        let changed = await fixture.wait(tries: 30) { fixture.model.phase != .choosing }
        #expect(!changed)
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing && fixture.model.notice == .disconnected)
    }

    /// Two cards are nearby. The first is connected, and its key is still being written.
    private func connectedWhileTheKeychainWaits() async throws -> CardFixture {
        let fixture = await CardFixture(cards: [Synthetic.card, Synthetic.second])
        await fixture.scan()
        fixture.model.select(try #require(fixture.model.cards.first { $0.name == "Get-Synthetic" }))
        await fixture.connect()
        await fixture.store.hold(.write)
        fixture.model.submitKey(Synthetic.key)
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        #expect(fixture.model.connectedCard != nil)
        #expect(await fixture.radio.openLinks == 1)
        return fixture
    }

    @Test(arguments: [false, true])
    func disconnectingClosesTheLinkWhileTheKeychainStillWaits(writeFails: Bool) async throws {
        let fixture = try await connectedWhileTheKeychainWaits()
        fixture.model.disconnect()
        #expect(await fixture.wait(tries: 100) { await fixture.radio.openLinks == 0 })
        #expect(await fixture.store.waiting == 1)
        #expect(fixture.model.phase == .choosing && fixture.model.notice == .disconnected)
        await fixture.store.set(failsWrites: writeFails)
        await fixture.store.release()
        await fixture.model.settle()
        #expect(fixture.model.phase == .choosing && fixture.model.notice == .disconnected)
        #expect(!fixture.model.canRetrySave)
        #expect(try await fixture.savedKey() == (writeFails ? nil : Synthetic.key)) // the card had accepted it
    }

    enum NextStep: CaseIterable, Sendable { case reconnect, anotherCard, scan, cancel }

    @Test(arguments: NextStep.allCases)
    func stepAfterDisconnectingWaitsAndUsesANewConnection(next: NextStep) async throws {
        let fixture = try await connectedWhileTheKeychainWaits()
        fixture.model.disconnect()
        switch next {
        case .reconnect, .cancel:
            fixture.model.connectSelected()
            #expect(fixture.model.submitKey(Synthetic.key))
            if next == .cancel { fixture.model.cancel() }
        case .anotherCard:
            fixture.model.select(try #require(fixture.model.cards.first { $0.name == "Get-Second" }))
            fixture.model.connectSelected()
            #expect(fixture.model.submitKey(Synthetic.otherKey))
        case .scan: fixture.model.scan()
        }
        #expect(await fixture.wait(tries: 100) { await fixture.radio.openLinks == 0 })
        let started = await fixture.wait(tries: 30) { await fixture.radio.scans > 1 }
        #expect(!started) // one step at a time
        await fixture.store.release()
        await fixture.model.settle()
        switch next {
        case .reconnect: #expect(fixture.model.connectedCard?.name == "Get-Synthetic")
        case .anotherCard: #expect(fixture.model.connectedCard?.name == "Get-Second")
        case .scan, .cancel: #expect(fixture.model.phase == .choosing)
        }
        let connects = next == .reconnect || next == .anotherCard
        #expect(await fixture.radio.openLinks == (connects ? 1 : 0))
        #expect(await fixture.radio.scans == (next == .cancel ? 1 : 2))
        #expect(try await fixture.savedKey() == Synthetic.key)
        #expect(try await fixture.savedKey(Synthetic.second) == (next == .anotherCard ? Synthetic.otherKey : nil))
    }

    // As when disconnecting: an unanswered question of the keychain must not keep the card busy.
    @Test func replacingAKeyClosesTheLinkWhileTheKeychainStillWaits() async throws {
        let fixture = await CardFixture()
        await fixture.pair()
        let saved = try #require(fixture.model.savedCards.first)
        await fixture.store.hold(.write)
        #expect(fixture.model.importTransport(Synthetic.transport))
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        #expect(fixture.model.replaceKey(of: saved, with: Synthetic.key))
        #expect(await fixture.wait(tries: 100) { await fixture.radio.openLinks == 0 })
        #expect(await fixture.store.waiting == 1)
        await fixture.store.release()
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil && fixture.model.notice == .keyReplaced)
    }

    // The card page and the settings can appear together.
    @Test func storedValuesAreReadOnlyOnce() async {
        let filled = await CardFixture()
        await filled.pair()
        let before = await filled.store.reads
        _ = await CardFixture(store: filled.store)
        let once = await filled.store.reads - before
        let model = CardModel(radio: DemoRadio(cards: []), store: filled.store)
        model.load()
        model.load()
        await model.settle()
        #expect(model.transport == .ready)
        #expect(await filled.store.reads - before == 2 * once)
    }

    @Test func lateLossOfTheOldConnectionDoesNotEndAReplacement() async throws {
        let fixture = await CardFixture()
        await fixture.pair()
        let saved = try #require(fixture.model.savedCards.first)
        await fixture.store.hold(.write)
        #expect(fixture.model.importTransport(Synthetic.transport))
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        #expect(fixture.model.replaceKey(of: saved, with: Synthetic.key))
        await fixture.radio.dropLinks()
        let changed = await fixture.wait(tries: 30) { fixture.model.phase != .scanning }
        #expect(!changed)
        #expect(fixture.model.notice == nil)
        await fixture.store.release()
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil && fixture.model.notice == .keyReplaced)
    }

    @Test(arguments: [false, true])
    func cardThatHasLeftIsNotFoundInTheNewScan(anotherIsNearby: Bool) async {
        let fixture = await CardFixture()
        await fixture.pair()
        fixture.model.disconnect()
        await fixture.radio.update { $0.cards = anotherIsNearby ? [Synthetic.second] : [] }
        await fixture.connect()
        #expect(fixture.model.phase == .problem(.notFound))
        #expect(fixture.model.selected == nil)
        let found: [String] = anotherIsNearby ? ["Get-Second"] : []
        #expect(fixture.model.cards.map(\.name) == found)
        #expect(await fixture.radio.attempts == 1) // only the first pairing
        await fixture.radio.update { $0.cards = [Synthetic.card, Synthetic.second] }
        fixture.model.perform(.scanAgain)
        await fixture.model.settle()
        #expect(fixture.model.connectedCard?.name == "Get-Synthetic")
        #expect(fixture.model.selected?.name == "Get-Synthetic")
    }

    @Test func importThatEndsAfterDisconnectingDoesNotReplaceTheNotice() async {
        let fixture = await CardFixture()
        await fixture.pair()
        await fixture.store.hold(.write)
        fixture.model.importTransport(Synthetic.transport)
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        fixture.model.disconnect()
        await fixture.store.release()
        await fixture.model.settle()
        #expect(fixture.model.notice == .disconnected)
    }

    @Test func readThatEndsAfterCancellingDoesNotChangeThePhase() async throws {
        let fixture = await CardFixture()
        await fixture.pair()
        let saved = try #require(fixture.model.savedCards.first)
        fixture.model.disconnect()
        await fixture.store.set(failsReads: true)
        await fixture.connect()
        #expect(fixture.model.phase == .problem(.keychainUnreadable))
        await fixture.store.hold(.read)
        fixture.model.perform(.readAgain)
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        #expect(fixture.model.replaceKey(of: saved, with: Synthetic.otherKey))
        fixture.model.cancel()
        await fixture.store.release()
        await fixture.model.settle()
        #expect(fixture.model.phase == .idle && fixture.model.notice == .oldKeyKept)
    }

    // Otherwise the saved cards would never be read.
    @Test func transportIsNotImportedBeforeTheSavedValuesWereRead() async {
        let store = MemoryCredentialStore()
        let model = CardModel(radio: DemoRadio(cards: []), store: store)
        #expect(!model.importTransport(Synthetic.transport))
        await model.settle()
        #expect(await store.writes == 0)
    }

    // MARK: A key that is not saved yet

    @Test func anotherNoticeDoesNotHideTheUnsavedKey() async throws {
        let fixture = await CardFixture()
        await fixture.store.set(failsWrites: true)
        await fixture.pair()
        #expect(fixture.model.canRetrySave)
        fixture.model.importTransport(Synthetic.transport)
        await fixture.model.settle()
        #expect(fixture.model.notice == .transportNotSaved && fixture.model.canRetrySave)
        await fixture.store.set(failsWrites: false)
        fixture.model.retrySave()
        await fixture.model.settle()
        #expect(fixture.model.notice == .keySaved && !fixture.model.canRetrySave)
        #expect(try await fixture.savedKey() == Synthetic.key)
    }

    @Test func unsavedKeyIsForgottenWithItsConnection() async throws {
        let fixture = await pairedWithOutdatedKey()
        let saved = try #require(fixture.model.savedCards.first)
        await fixture.store.set(failsWrites: true)
        fixture.model.replaceKey(of: saved, with: Synthetic.otherKey)
        await fixture.model.settle()
        #expect(fixture.model.canRetrySave)
        fixture.model.replaceKey(of: saved, with: Synthetic.otherKey)
        #expect(!fixture.model.canRetrySave) // at once, not when the new connection ends
        await fixture.model.settle()
        #expect(fixture.model.canRetrySave)
        fixture.model.disconnect()
        #expect(!fixture.model.canRetrySave)
        await fixture.model.settle()
        fixture.model.replaceKey(of: saved, with: Synthetic.otherKey)
        await fixture.model.settle()
        #expect(fixture.model.canRetrySave)
        await fixture.radio.dropLinks()
        #expect(await fixture.wait { fixture.model.phase == .problem(.interrupted) })
        #expect(!fixture.model.canRetrySave)
    }

    // What views, logs of the model or a crash report could print about it.
    @Test func modelDoesNotShowTheKeyItIsTrying() async {
        let fixture = await CardFixture()
        await fixture.scan()
        await fixture.connect()
        await fixture.radio.update { $0.connectFailure = .connectionFailed }
        await fixture.submit(Synthetic.key)
        var text = ""
        dump(fixture.model, to: &text)
        #expect(!text.contains(Synthetic.key) && !text.contains(Synthetic.transport))
    }
}
