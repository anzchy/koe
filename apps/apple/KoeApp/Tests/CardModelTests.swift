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
        #expect(fixture.model.connectedCard == ConnectedCard(name: "Get-Synthetic", firmware: "0.2.5"))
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
