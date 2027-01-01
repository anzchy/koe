import Foundation
import Testing
@testable import KoeAppCore

/// What VoiceOver is given to read. Whether it is read is tested with the views.
@MainActor @Suite(.timeLimit(.minutes(1))) struct AnnouncementTests {
    /// What is read from `earlier` up to now.
    private func read(_ model: CardModel, after earlier: CardMoment) -> String? { model.moment.announcement(after: earlier) }

    // MARK: The card

    @Test func connectionAndRefusedKeychainAreOneSentence() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.store.set(failsWrites: true)
        await fixture.scan()
        await fixture.connect()
        let earlier = model.moment
        await fixture.submit(Synthetic.key)
        #expect(read(model, after: earlier) == CardNotice.keyNotSaved.text)
        #expect(CardNotice.keyNotSaved.text.hasPrefix("已连接") && CardNotice.newKeyNotSaved.text.contains("连接"))
        #expect(model.moment.isImportant && !earlier.isImportant)
        #expect(read(model, after: model.moment) == nil)
        // The same failure once more is news again.
        let first = model.moment
        model.retrySave()
        await model.settle()
        #expect(read(model, after: first) == CardNotice.keyNotSaved.text)
    }

    // Otherwise "connected" would be cut off, or cut off the failure that follows.
    @Test func connectionIsNotReadBeforeTheKeychainAnswers() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.scan()
        await fixture.connect()
        let connecting = model.moment
        await fixture.store.hold(.write)
        model.submitKey(Synthetic.key)
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        let waiting = model.moment
        #expect(model.connectedCard != nil && read(model, after: connecting) == nil)
        await fixture.store.release()
        await model.settle()
        #expect(read(model, after: waiting) == "已连接。" + CardNotice.keySaved.text)
    }

    @Test func connectionThatIsLostBeforeTheKeychainAnswersIsRead() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.scan()
        await fixture.connect()
        await fixture.store.hold(.write)
        model.submitKey(Synthetic.key)
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
        let waiting = model.moment
        model.disconnect()
        let ended = model.moment
        #expect(read(model, after: waiting) == CardNotice.disconnected.text)
        await fixture.store.release()
        await model.settle()
        #expect(read(model, after: ended) == nil) // not once more
    }

    @Test func storedKeyOnlySaysThatItIsConnected() async {
        let first = await CardFixture()
        await first.pair()
        let fixture = await CardFixture(store: first.store)
        await fixture.scan()
        let earlier = fixture.model.moment
        await fixture.connect()
        #expect(read(fixture.model, after: earlier) == "已连接")
    }

    @Test func importedConfigurationIsReadWithItsResult() async {
        let fixture = await CardFixture(withTransport: false), model = fixture.model
        await fixture.store.set(failsWrites: true)
        for _ in 0..<2 {
            let earlier = model.moment
            model.importTransport(Synthetic.transport)
            await model.settle()
            #expect(read(model, after: earlier) == CardNotice.transportNotSaved.text)
        }
        await fixture.store.set(failsWrites: false)
        let earlier = model.moment
        model.importTransport(Synthetic.transport)
        await model.settle()
        #expect(read(model, after: earlier) == CardNotice.transportSaved.text)
    }

    @Test func failedConnectionAndLossAreNamed() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.scan()
        await fixture.connect()
        let entering = model.moment
        await fixture.submit(Synthetic.otherKey)
        #expect(read(model, after: entering) == CardProblem.wrongKey.title)
        model.perform(.editKey)
        await fixture.submit(Synthetic.key)
        let connected = model.moment
        await fixture.radio.dropLinks()
        #expect(await fixture.wait { model.connectedCard == nil })
        #expect(read(model, after: connected) == CardProblem.interrupted.title)
    }

    @Test func disconnectingIsReadOnce() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.pair()
        let earlier = model.moment
        model.disconnect()
        #expect(read(model, after: earlier) == CardNotice.disconnected.text) // not "choose a card" as well
        let ended = model.moment
        await model.settle()
        #expect(read(model, after: ended) == nil)
    }

    // The download says how the connection ended.
    @Test func downloadSpeaksForItsConnection() async throws {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.pair()
        let connected = model.moment
        let lent = try #require(model.beginDownload())
        #expect(read(model, after: connected) == nil)
        let downloading = model.moment
        model.endDownload(over: lent)
        #expect(model.notice == .downloadEnded && read(model, after: downloading) == nil)
        let text = DownloadText()
        for ending in [DownloadEnding.partial, .cancelled, .failed(.checkFailed)] {
            #expect(text.announcement(.finished(ending)) == text.title(.finished(ending)) + "。要继续下载，请重新连接录音卡。")
        }
        #expect(text.announcement(.finished(.completed)) == text.title(.finished(.completed))) // nothing to go on with
        #expect(text.announcement(.finished(.failed(.connectionLost))) == DownloadProblem.connectionLost.title)
        #expect(text.announcement(.running(.receiving)) == nil)
    }

    /// Up to the moment when the card has accepted a key and the keychain has not answered.
    private func startSavingKey(_ fixture: CardFixture) async {
        await fixture.scan()
        await fixture.connect()
        await fixture.store.hold(.write)
        fixture.model.submitKey(Synthetic.key)
        #expect(await fixture.wait { await fixture.store.waiting == 1 })
    }

    // The keychain's answer is not about the connection, so the download does not tell it.
    @Test func keychainThatRefusesDuringADownloadIsRead() async throws {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.store.set(failsWrites: true)
        await startSavingKey(fixture)
        let waiting = model.moment
        let lent = try #require(model.beginDownload())
        let downloading = model.moment
        #expect(read(model, after: waiting) == nil)
        await fixture.store.release()
        await model.settle()
        #expect(read(model, after: downloading) == CardNotice.keyNotSaved.text)
        #expect(read(model, after: waiting) == CardNotice.keyNotSaved.text) // both before the next update
        #expect(model.moment.isImportant)
        let refused = model.moment
        model.endDownload(over: lent)
        #expect(model.notice == .downloadEnded && read(model, after: refused) == nil)
    }

    @Test func anotherRefusalDuringADownloadIsRead() async throws {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.store.set(failsWrites: true)
        await fixture.pair()
        let lent = try #require(model.beginDownload())
        for _ in 0..<2 {
            let earlier = model.moment
            model.retrySave()
            await model.settle()
            #expect(read(model, after: earlier) == CardNotice.keyNotSaved.text)
        }
        await fixture.store.set(failsWrites: false)
        let refused = model.moment
        model.retrySave()
        await model.settle()
        #expect(read(model, after: refused) == CardNotice.keySaved.text)
        let saved = model.moment
        model.endDownload(over: lent)
        #expect(read(model, after: saved) == nil)
    }

    // MARK: What the keychain has answered just before something else

    /// A view that was not updated in between sees only the last of several states.
    private func expectUnread(_ failure: CardNotice, then end: String?, in model: CardModel, after seen: CardMoment) {
        let text = failure.textWhenOver
        #expect(model.notice != failure) // the page shows something else by now
        #expect(read(model, after: seen) == [text, end].compactMap { $0 }.joined())
        #expect(model.moment.isImportant(after: seen))
        #expect(read(model, after: model.moment) == nil && !text.contains("已连接"))
    }

    @Test func refusalJustBeforeTheDownloadEndsIsRead() async throws {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.store.set(failsWrites: true)
        await startSavingKey(fixture)
        let lent = try #require(model.beginDownload())
        let downloading = model.moment
        await fixture.store.release()
        await model.settle()
        let refused = model.moment
        model.endDownload(over: lent)
        expectUnread(.keyNotSaved, then: nil, in: model, after: downloading)
        #expect(read(model, after: refused) == nil && !model.moment.isImportant(after: refused)) // read already
    }

    @Test func anotherRefusalJustBeforeTheDownloadEndsIsRead() async throws {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.store.set(failsWrites: true)
        await fixture.pair()
        let lent = try #require(model.beginDownload())
        let first = model.moment
        model.retrySave()
        await model.settle()
        model.endDownload(over: lent)
        expectUnread(.keyNotSaved, then: nil, in: model, after: first)
    }

    @Test func refusalJustBeforeDisconnectingIsRead() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.store.set(failsWrites: true)
        await startSavingKey(fixture)
        let waiting = model.moment
        await fixture.store.release()
        await model.settle()
        model.disconnect()
        expectUnread(.keyNotSaved, then: CardNotice.disconnected.text, in: model, after: waiting)
    }

    @Test func refusalJustBeforeTheConnectionIsLostIsRead() async {
        let fixture = await CardFixture(), model = fixture.model
        await fixture.pair()
        model.disconnect()
        await model.settle()
        await fixture.scan()
        await fixture.store.set(failsWrites: true)
        #expect(model.replaceKey(of: model.savedCards[0], with: Synthetic.key))
        let replacing = model.moment
        await model.settle()
        #expect(model.notice == .newKeyNotSaved)
        await fixture.radio.dropLinks()
        #expect(await fixture.wait { model.connectedCard == nil })
        expectUnread(.newKeyNotSaved, then: CardProblem.interrupted.title, in: model, after: replacing)
    }

    @Test func whatHasFailedIsImportant() async {
        let fixture = await CardFixture(cards: []), model = fixture.model
        await fixture.scan()
        #expect(model.phase == .problem(.notFound) && model.moment.isImportant)
        for phase in [DownloadPhase.paused(.interrupted), .finished(.failed(.checkFailed))] { #expect(phase.isProblem) }
        for phase in [DownloadPhase.idle, .running(.preparing), .stopping, .finished(.completed), .finished(.cancelled)] { #expect(!phase.isProblem) }
    }

    // MARK: Why something cannot be replaced

    @Test func lockedValuesSayWhy() async throws {
        let store = MemoryCredentialStore()
        let fixture = await CardFixture(store: store, withTransport: false), model = fixture.model
        #expect(model.transportLock == nil && model.keyLock == .noTransport)
        model.importTransport(Synthetic.transport)
        await model.settle()
        #expect(model.transportLock == nil && model.keyLock == nil)
        model.scan()
        #expect(model.transportLock == .busy && model.keyLock == .busy)
        await model.settle()
        await fixture.connect()
        await fixture.submit(Synthetic.key)
        #expect(model.keyLock == nil)
        _ = try #require(model.beginDownload())
        #expect(model.transportLock == .downloading && model.keyLock == .downloading)
        await store.set(failsReads: true)
        let unread = CardModel(radio: fixture.radio, store: store)
        #expect(unread.transportLock == .reading)
        unread.load()
        await unread.settle()
        #expect(unread.transportLock == .unreadable && unread.keyLock == .unreadable)
        #expect(Set(CardEditLock.allCases.map(\.text)).count == CardEditLock.allCases.count)
    }

    // MARK: The library and its recordings

    @Test func libraryThatCannotBeOpenedIsNamedOnce() async {
        let stub = StubLibrary([.synthetic("one")]), library = LibraryModel(stub)
        await library.load()
        #expect(library.announcement == nil)
        library.renaming = library.recording("one")
        await stub.refuseTitles()
        await stub.answer(problem: .inUse)
        #expect(await !library.rename("one", to: "新标题"))
        #expect(library.announcement == nil) // first that the title was not saved
        library.renaming = nil
        #expect(library.announcement?.text == LibraryProblem.inUse.title)
    }

    @Test func playbackFailureIsExplained() async {
        let engine = FakeEngine()
        let player = PlayerModel(files: { .file(URL(filePath: "/synthetic/" + $0)) }, engine: engine, controls: nil, pollInterval: nil)
        player.show(.synthetic("one"))
        player.play()
        await player.settle()
        #expect(player.phase == .playing && player.announcement == nil)
        await engine.answer(.interrupted)
        await player.tick()
        #expect(player.announcement?.text == PlaybackProblem.stopped.message)
        await engine.refuseOpening(.undecodable)
        player.show(.synthetic("two"))
        #expect(player.announcement == nil)
        await player.settle()
        #expect(player.announcement?.text == PlaybackProblem.undecodable.message)
    }

    // Between two updates of a view only the last state is seen, so the two have to differ.
    @Test func sameFailureOnceMoreIsNews() async {
        let library = LibraryModel(StubLibrary(problem: .missing))
        await library.load()
        let noLibrary = library.announcement
        await library.load()
        #expect(library.announcement?.text == noLibrary?.text && library.announcement != noLibrary)

        let engine = FakeEngine()
        await engine.refuseOpening(.undecodable)
        let player = PlayerModel(files: { .file(URL(filePath: "/synthetic/" + $0)) }, engine: engine, controls: nil, pollInterval: nil)
        player.show(.synthetic("one"))
        await player.settle()
        let noSound = player.announcement
        #expect(noSound != nil && player.announcement == noSound)
        player.retry()
        await player.settle()
        #expect(player.announcement?.text == noSound?.text && player.announcement != noSound)
    }

    @Test func sameFailureOfTheLoginOnceMoreIsNews() async {
        let store = MemoryCredentialStore(failsReads: true, failsWrites: true)
        let login = HotspotLoginModel(store: store, pasteboard: StubPasteboard()) { _ in }
        await login.load(for: SyntheticHotspot.account)
        let unread = login.announcement
        login.reload()
        await login.settle()
        #expect(login.announcement?.text == unread?.text && login.announcement != unread)
        #expect(login.announcement?.isImportant == true)
        await store.set(failsReads: false)
        login.reload()
        await login.settle()
        #expect(login.state == .missing && login.announcement == nil)
        _ = login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase)
        await login.settle()
        let refused = login.announcement
        #expect(refused?.text == HotspotLoginNotice.notSaved.text && refused?.isImportant == true)
        _ = login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase)
        await login.settle()
        #expect(login.announcement?.text == refused?.text && login.announcement != refused)
    }

    @Test func selectingAllNewSaysHowMany() async {
        let fixture = CardListFixture([.synthetic("new"), .synthetic("other", bytes: 2_000_000), .synthetic("old")], copies: ["old": .inLibrary])
        #expect(fixture.list.selectAllNew() == "没有选择录音")
        await fixture.open()
        #expect(fixture.list.selectAllNew() == fixture.list.selectionText)
        #expect(fixture.list.selectionText.hasPrefix("已选 2 条"))
    }

    @Test func interruptedDownloadIsReadWhenItCanBeReached() async {
        let fixture = SwitchFixture(hasLogin: false), downloads = DownloadModel(library: nil)
        #expect(downloads.earlierAnnouncement(behind: fixture.model) == nil)
        downloads.show(interrupted: [InterruptedDownload(id: UUID(), title: "synthetic", isSaved: false)], recovered: 0)
        #expect(downloads.earlierAnnouncement(behind: fixture.model)?.text.contains("上次下载中断") == true)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) {}
        await fixture.settle()
        #expect(fixture.model.isPresented && downloads.earlierAnnouncement(behind: fixture.model) == nil)
        fixture.model.cancel()
        #expect(downloads.earlierAnnouncement(behind: fixture.model) != nil)
        downloads.show(.running(.receiving))
        #expect(downloads.earlierAnnouncement(behind: fixture.model) == nil)
    }

    // MARK: Switching the network

    @Test func markerThatRemainsIsReadEachTime() async throws {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(failsClearing: true)), model = fixture.model
        await fixture.run(fixture.hotspot())
        let report = try #require(fixture.report)
        #expect(report.ending == .done)
        for _ in 0..<2 {
            let earlier = model.moment
            model.finish()
            await fixture.settle()
            #expect(model.moment.announcement(after: earlier) == report.markerNote)
        }
        #expect(model.moment.announcement(after: model.moment) == nil)
        #expect(report.markerNote.contains(report.finishTitle))
        // Shown again later, it is part of the result.
        #expect(model.moment.announcement(after: nil)?.hasSuffix(report.markerNote) == true)
        await fixture.marker.set(failsClearing: false)
        model.finish()
        await fixture.settle()
        #expect(model.moment.announcement(after: nil) == nil)
    }

    @Test func switchReadsEachStepOnce() {
        func moment(_ phase: SwitchPhase) -> SwitchMoment {
            SwitchMoment(phase: phase, markerRemains: false, failedClearings: 0, isLoginUnreadable: false)
        }
        let joining = moment(.joining(.waiting))
        #expect(joining.announcement(after: nil) == joining.announcement(after: moment(.preparing)))
        #expect(joining.announcement(after: nil) == SwitchPhase.joining(.waiting).title)
        #expect(moment(.joining(.checking)).announcement(after: joining) == nil)
        #expect(moment(.joining(.refused)).announcement(after: joining) == JoinStatus.refused.text)
        #expect(joining.announcement(after: joining) == nil && moment(.idle).announcement(after: joining) == nil)
    }

    @Test func unreadableLoginIsReadWithTheStep() async {
        let fixture = SwitchFixture(), model = fixture.model
        await fixture.store.set(failsReads: true)
        model.prepareLogin(for: SyntheticHotspot.account) {}
        await fixture.settle()
        #expect(model.phase == .enteringLogin)
        #expect(model.moment.announcement(after: nil) == SwitchPhase.enteringLogin.title + "。" + HotspotLoginModel.unreadableText)
        #expect(model.login.announcement?.text == HotspotLoginModel.unreadableText)
    }

    @Test func firstStoredLoginIsRead() async {
        let fixture = SwitchFixture(hasLogin: false), login = fixture.model.login
        fixture.model.prepareLogin(for: SyntheticHotspot.account) {}
        await fixture.settle()
        #expect(login.state == .missing && login.announcement == nil)
        #expect(login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await login.settle()
        #expect(login.notice == .saved && login.announcement?.text == HotspotLoginNotice.saved.text)
        #expect(!HotspotLoginNotice.saved.isWarning)
    }

    // The window of the switch and the settings can show the same login.
    @Test func onlyOneWindowReadsTheLogin() async {
        let fixture = SwitchFixture(), model = fixture.model
        #expect(!model.showsLogin)
        await fixture.offer(fixture.hotspot())
        #expect(model.phase == .confirming([]) && model.showsLogin)
        model.start()
        await fixture.settle()
        #expect(fixture.report != nil && !model.showsLogin)
    }

    @Test func menuDoesNotEndTheBatchBehindTheWindow() async {
        let fixture = SwitchFixture(hasLogin: false), downloads = DownloadModel(library: nil)
        #expect(!downloads.canCancelAll(behind: fixture.model))
        downloads.show(.running(.receiving))
        #expect(downloads.canCancelAll(behind: fixture.model))
        downloads.show(.paused(.wifiStopped))
        #expect(downloads.canCancelAll(behind: fixture.model))
        fixture.model.prepareLogin(for: SyntheticHotspot.account) {}
        await fixture.settle()
        #expect(fixture.model.isPresented && !downloads.canCancelAll(behind: fixture.model))
        fixture.model.cancel()
        #expect(downloads.canCancelAll(behind: fixture.model))
    }

    // MARK: Secrets

    @Test func nothingReadContainsASecret() async {
        let fixture = await CardFixture(), model = fixture.model
        var heard: [String] = [], earlier = model.moment
        func listen() {
            if let text = model.moment.announcement(after: earlier) { heard.append(text) }
            earlier = model.moment
        }
        await fixture.scan(); listen()
        await fixture.connect(); listen()
        await fixture.submit(Synthetic.key); listen()
        model.disconnect(); listen()
        let hotspot = SwitchFixture(hasLogin: false), login = hotspot.model.login
        hotspot.model.prepareLogin(for: SyntheticHotspot.account) {}
        await hotspot.settle()
        _ = login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase)
        await login.settle()
        heard += [login.announcement?.text, hotspot.model.moment.announcement(after: nil)].compactMap { $0 }
        #expect(heard.count == 6)
        let all = heard.joined(separator: "\n").lowercased()
        for secret in [Synthetic.key, Synthetic.transport, "synthetic"] { #expect(!all.contains(secret)) }
    }
}
