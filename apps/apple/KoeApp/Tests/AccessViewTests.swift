import AppKit
import KoeSession
import SwiftUI
import Testing
@testable import KoeAppCore
@testable import KoeAppUI

/// Real views in windows that are never shown, with simulated models. Keys are given to the
/// window directly, so nothing reaches the desktop, and what VoiceOver would read is noted.
@MainActor private final class HiddenWindow {
    private let window: NSWindow
    private(set) var heard: [String] = []
    /// Those of `heard` that are not to be cut off.
    private(set) var important: [String] = []

    init(_ view: some View, width: CGFloat = 600, height: CGFloat = 600) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let announcer = Announcer { [weak self] text, isImportant in
            self?.heard.append(text)
            if isImportant { self?.important.append(text) }
        }
        window.contentView = NSHostingView(rootView: view.environment(\.announce, announcer))
        update()
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    /// Lets SwiftUI take over what has changed.
    func update() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }

    /// Gives up after a while, and when the test is cancelled.
    func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<500 where !Task.isCancelled {
            update()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Long enough for a second announcement to arrive.
    func rest() async {
        for _ in 0..<20 where !Task.isCancelled {
            update()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// As a shortcut of a button. `false` if none has it.
    @discardableResult func press(_ key: String, code: UInt16) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
        else { return false }
        return window.performKeyEquivalent(with: event)
    }
    func pressEscape() -> Bool { press("\u{1B}", code: 53) }
    func pressReturn() -> Bool { press("\r", code: 36) }

    var fields: [NSTextField] {
        func all(in view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(all) }
        return window.contentView.map(all)?.filter(\.isEditable) ?? []
    }
    /// The field that has the focus.
    var focused: NSTextField? { (window.firstResponder as? NSTextView)?.delegate as? NSTextField }
    func focus(_ field: NSTextField?) { window.makeFirstResponder(field) }
    /// Return while typing, which a field gets before any button.
    func commitTyping() { (window.firstResponder as? NSTextView)?.insertNewline(nil) }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct AccessViewTests {
    private func app(_ stub: StubLibrary = StubLibrary()) -> AppModel { AppModel(.standard, library: stub) }

    private func listener(_ app: AppModel, _ card: CardModel, _ network: NetworkSwitchModel) -> HiddenWindow {
        HiddenWindow(Text("synthetic").modifier(MainAnnouncements(model: app, card: card, network: network)))
    }

    // MARK: Read once, whatever page is shown

    @Test func libraryPageHearsOfTheCardOnce() async {
        let app = app(), card = await CardFixture(), network = SwitchFixture()
        await card.store.set(failsWrites: true)
        #expect(app.page == .library)
        let window = HiddenWindow(MainView(model: app, card: card.model, network: network.model, quitter: nil), width: 1_120, height: 720)
        defer { window.close() }
        await card.pair()
        #expect(await window.wait { window.heard.contains(CardNotice.keyNotSaved.text) })
        card.model.disconnect()
        #expect(await window.wait { window.heard.contains(CardNotice.disconnected.text) })
        await window.rest()
        #expect(!window.heard.contains("已连接"))
        #expect(window.heard.filter { $0 == CardNotice.keyNotSaved.text || $0 == CardNotice.disconnected.text }.count == 2)
    }

    // The window is not updated between the keychain's answer and the end of the download.
    @Test func refusalJustBeforeTheDownloadEndsIsReadOnce() async throws {
        let app = app(), card = await CardFixture(), network = SwitchFixture(), model = card.model
        await card.store.set(failsWrites: true)
        await card.scan()
        await card.connect()
        await card.store.hold(.write)
        model.submitKey(Synthetic.key)
        #expect(await card.wait { await card.store.waiting == 1 })
        let lent = try #require(model.beginDownload())
        app.downloads.show(.running(.receiving))
        let window = listener(app, model, network.model)
        defer { window.close() }
        await window.rest()
        #expect(window.heard.isEmpty)
        // Each turn of the run loop comes here first, and only then to SwiftUI.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, .min) { _, _ in
            MainActor.assumeIsolated { if model.notice == .keyNotSaved { model.endDownload(over: lent) } }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        await card.store.release()
        #expect(await window.wait { model.notice == .downloadEnded })
        let failure = CardNotice.keyNotSaved.textWhenOver, end = DownloadText().announcement(.finished(.partial))
        #expect(await window.wait { window.heard == [failure] })
        app.downloads.show(.finished(.partial))
        #expect(await window.wait { window.heard == [failure, end] })
        await window.rest()
        #expect(window.heard.count == 2 && window.important == [failure])
    }

    @Test func cardPageDoesNotReadItTwice() async {
        let app = app(), card = await CardFixture(), network = SwitchFixture()
        app.connectCard()
        let window = HiddenWindow(MainView(model: app, card: card.model, network: network.model, quitter: nil), width: 1_120, height: 720)
        defer { window.close() }
        await card.scan()
        #expect(await window.wait { window.heard.contains("请选择录音卡") })
        await window.rest()
        #expect(window.heard.filter { $0 == "请选择录音卡" }.count == 1)
    }

    @Test func libraryAndPlaybackProblemsAreReadOnce() async {
        let stub = StubLibrary([.synthetic("one")]), app = app(stub), card = await CardFixture(), network = SwitchFixture()
        await app.library.load()
        let window = listener(app, card.model, network.model)
        defer { window.close() }
        // The stub names a file that does not exist, so it cannot be opened.
        app.player.show(app.library.recording("one"))
        #expect(await window.wait { app.player.announcement != nil && window.heard == [app.player.announcement?.text] })
        await stub.answer(problem: .missing)
        await app.library.load()
        #expect(await window.wait { window.heard.last == LibraryProblem.missing.title })
        await window.rest()
        #expect(window.heard.count == 2)
        // The same once more, however short the time between.
        await app.library.load()
        app.player.retry()
        await app.player.settle()
        #expect(await window.wait { window.heard.count == 4 })
        await window.rest()
        #expect(window.heard.count == 4 && window.important == window.heard)
    }

    @Test func interruptedDownloadIsReadOnce() async {
        let app = app(), card = await CardFixture(), network = SwitchFixture()
        let window = listener(app, card.model, network.model)
        defer { window.close() }
        app.downloads.show(interrupted: [InterruptedDownload(id: UUID(), title: "synthetic", isSaved: false)], recovered: 0)
        #expect(await window.wait { window.heard == [app.downloads.earlierText] })
        await window.rest()
        #expect(window.heard.count == 1)
        // Hidden and shown again, it is not news. Another result is.
        app.downloads.show(.running(.receiving))
        await window.rest()
        app.downloads.show(.idle)
        await window.rest()
        #expect(window.heard.count == 1)
        app.downloads.show(interrupted: [], recovered: 1)
        #expect(await window.wait { window.heard.count == 2 && window.heard.last == app.downloads.earlierText })
    }

    @Test func failuresAreNotCutOff() async {
        let app = app(), card = await CardFixture(), network = SwitchFixture(), text = DownloadText()
        let window = listener(app, card.model, network.model)
        defer { window.close() }
        await card.scan()
        #expect(await window.wait { window.heard.last == "请选择录音卡" })
        #expect(window.important.isEmpty)
        await card.connect()
        await window.rest()
        await card.submit(Synthetic.otherKey)
        #expect(await window.wait { window.important == [CardProblem.wrongKey.title] })
        let paused = DownloadPhase.paused(.interrupted), failed = DownloadPhase.finished(.failed(.checkFailed))
        for (count, phase) in [(2, paused), (3, failed)] {
            app.downloads.show(phase)
            #expect(await window.wait { window.important.count == count && window.important.last == text.announcement(phase) })
        }
        app.downloads.show(.finished(.cancelled))
        #expect(await window.wait { window.heard.last == text.announcement(.finished(.cancelled)) })
        app.downloads.show(.idle)
        // Each failed look at the last downloads, also if nothing else has changed.
        for count in 4...5 {
            app.downloads.show(interrupted: [], recovered: 0, failed: true)
            #expect(await window.wait { window.important.count == count && window.important.last == app.downloads.earlierText })
        }
    }

    // MARK: Without the main window

    @Test func settingsReadTheKeychainsAnswerWhileTheyAreAlone() async {
        let card = await CardFixture(), network = SwitchFixture()
        await card.store.set(failsWrites: true)
        let window = HiddenWindow(SettingsView(card: card.model, network: network.model))
        defer { window.close() }
        await card.pair()
        #expect(await window.wait { window.important.last == CardNotice.keyNotSaved.text })
        card.model.importTransport(Synthetic.otherTransport)
        #expect(await window.wait { window.important.last == CardNotice.transportNotSaved.text })
        await window.rest()
        #expect(window.heard.filter { $0 == CardNotice.keyNotSaved.text || $0 == CardNotice.transportNotSaved.text }.count == 2)
    }

    @Test func onlyOneOfTwoWindowsReadsTheCard() async {
        let app = app(), card = await CardFixture(), network = SwitchFixture(), text = CardNotice.transportNotSaved.text
        await card.store.set(failsWrites: true)
        let settings = HiddenWindow(SettingsView(card: card.model, network: network.model))
        let main = HiddenWindow(MainView(model: app, card: card.model, network: network.model, quitter: nil), width: 1_120, height: 720)
        defer { settings.close(); main.close() }
        await main.rest()
        card.model.importTransport(Synthetic.transport)
        #expect(await main.wait { main.heard.contains(text) })
        await settings.rest()
        #expect(main.heard.filter { $0 == text }.count == 1 && settings.heard.isEmpty)
        // From then on nobody else is there.
        main.close()
        await settings.rest()
        card.model.importTransport(Synthetic.transport)
        #expect(await settings.wait { settings.heard == [text] })
        #expect(main.heard.filter { $0 == text }.count == 1)
    }

    @Test func failedClearingIsReadInTheWindowOfTheSwitch() async throws {
        let fixture = SwitchFixture(marker: MemorySwitchMarker(failsClearing: true))
        await fixture.run(fixture.hotspot())
        let note = try #require(fixture.report).markerNote
        let window = HiddenWindow(NetworkSwitchView(network: fixture.model, downloads: DownloadModel(library: nil)))
        defer { window.close() }
        #expect(await window.wait { window.heard.count == 1 })
        for count in 2...3 {
            fixture.model.finish()
            await fixture.settle()
            #expect(await window.wait { window.heard.count == count })
            #expect(window.heard.last == note)
        }
    }

    // MARK: The title

    @Test func refusedTitleIsReadAndTheFieldGetsTheFocusBack() async throws {
        let stub = StubLibrary([.synthetic("one", title: "旧标题")]), library = LibraryModel(stub)
        await library.load()
        await stub.refuseTitles()
        let window = HiddenWindow(TitleEditor(library: library, recording: try #require(library.recording("one"))))
        defer { window.close() }
        let field = try #require(window.fields.first)
        window.focus(field)
        field.currentEditor()?.insertText("新标题")
        window.update()
        window.focus(nil)
        #expect(window.focused == nil)
        #expect(window.pressReturn())
        #expect(await window.wait { window.heard == [RecordingText.titleNotSaved] && window.focused != nil })
        #expect(window.focused === window.fields.first)
    }

    // MARK: Ending a batch

    // The network needs nothing, so only the marker keeps the result open.
    @Test func batchCanBeEndedWhileTheMarkerCannotBeCleared() async throws {
        let fixture = try await WiFiFixture(replies: ["one": .foreign], marker: MemorySwitchMarker(failsClearing: true))
        let network = fixture.network, downloads = fixture.downloads
        let window = HiddenWindow(NetworkSwitchView(network: network, downloads: downloads))
        defer { window.close() }
        #expect(await fixture.run())
        #expect(downloads.phase == .paused(.notTheCard) && fixture.report?.needsAttention == false)
        await window.rest()
        #expect(!window.pressEscape()) // "done" is enough
        for _ in 0..<2 {
            await fixture.finishSwitch()
            #expect(network.markerRemains && network.isPresented && !downloads.canCancelAll(behind: network))
        }
        await window.rest()
        #expect(window.pressEscape()) // puts the result aside
        #expect(await window.wait { !network.isPresented })
        #expect(downloads.phase == .paused(.notTheCard) && downloads.canCancelAll(behind: network))
        downloads.cancelAll()
        await fixture.settleDownloads()
        #expect(!downloads.isActive)
        #expect(await fixture.marker.read() != nil)
        #expect(!network.canQuit && network.phase != .idle)
        await fixture.close()
    }

    // MARK: Keys

    @Test func escapeDoesNotEndADownload() async {
        let downloads = DownloadModel(library: nil), network = SwitchFixture()
        downloads.show(.running(.receiving))
        let window = HiddenWindow(DownloadPanel(downloads: downloads, network: network.model))
        defer { window.close() }
        #expect(!window.pressEscape())
        await window.rest()
        #expect(downloads.phase == .running(.receiving))
    }

    @Test func escapeOnlyEndsASwitchBeforeItsTransfer() async {
        let fixture = SwitchFixture(), hotspot = fixture.hotspot()
        await hotspot.reply.close()
        await fixture.offer(hotspot)
        let window = HiddenWindow(NetworkSwitchView(network: fixture.model, downloads: DownloadModel(library: nil)))
        defer { window.close() }
        fixture.model.start()
        #expect(await window.wait { fixture.model.phase == .connected })
        #expect(!window.pressEscape())
        await window.rest()
        #expect(fixture.model.phase == .connected)
        await hotspot.reply.open()
        await fixture.settle()
        // Shows that the key does arrive where it has a meaning.
        fixture.model.finish()
        await fixture.settle()
        await fixture.offer(fixture.hotspot())
        await window.rest()
        #expect(fixture.model.phase == .confirming([]))
        #expect(window.pressEscape())
        #expect(await window.wait { fixture.model.phase == .idle })
    }

    @Test func returnInTheNameGoesOnToThePassword() async throws {
        let fixture = SwitchFixture(hasLogin: false)
        fixture.model.prepareLogin(for: SyntheticHotspot.account) {}
        await fixture.settle()
        let window = HiddenWindow(HotspotLoginView(login: fixture.model.login))
        defer { window.close() }
        #expect(await window.wait { window.fields.count == 2 })
        window.focus(window.fields.first { !($0 is NSSecureTextField) })
        await window.rest()
        #expect(window.focused != nil && !(window.focused is NSSecureTextField))
        window.commitTyping()
        #expect(await window.wait { window.focused is NSSecureTextField })
    }

    @Test func firstStoredLoginIsReadOnce() async {
        let fixture = SwitchFixture(hasLogin: false), login = fixture.model.login
        fixture.model.prepareLogin(for: SyntheticHotspot.account) {}
        await fixture.settle()
        let window = HiddenWindow(HotspotLoginView(login: login))
        let silent = HiddenWindow(HotspotLoginView(login: login, asksAtOnce: false, isSpoken: !fixture.model.showsLogin))
        defer { window.close(); silent.close() }
        #expect(login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await login.settle()
        #expect(await window.wait { window.heard == [HotspotLoginNotice.saved.text] })
        await window.rest()
        await silent.rest()
        #expect(window.heard.count == 1 && silent.heard.isEmpty)
    }

    @Test func loginThatCannotBeReadIsReadInTheSettings() async {
        let store = MemoryCredentialStore(failsReads: true)
        let login = HotspotLoginModel(store: store, pasteboard: StubPasteboard()) { _ in }
        await login.load(for: SyntheticHotspot.account)
        let window = HiddenWindow(HotspotLoginView(login: login, asksAtOnce: false))
        defer { window.close() }
        #expect(await window.wait { window.heard == [HotspotLoginModel.unreadableText] })
    }

    // MARK: The edge of the playback bar

    @Test func playbackBarHasAnEdgeThatStandsOutWithMoreContrast() throws {
        func edge(_ scheme: ColorScheme, _ contrast: ColorSchemeContrast) throws -> Double {
            let size = NSRect(x: 0, y: 0, width: 40, height: 40)
            let view = NSHostingView(rootView: KoeCardBorder().frame(width: size.width, height: size.height)
                .background(KoeTokens.Palette.bgElevated.color)
                .environment(\._colorSchemeContrast, contrast)) // otherwise only the system can set it
            view.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            view.frame = size
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            func light(_ x: Int) throws -> Double {
                Double(try #require(image.colorAt(x: x, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB)).greenComponent)
            }
            return abs(try light(0) - light(image.pixelsWide / 2))
        }
        for scheme in ColorScheme.allCases {
            let usual = try edge(scheme, .standard), increased = try edge(scheme, .increased)
            #expect(usual > 0.02 && increased > 2 * usual)
        }
    }
}
