import AppKit
import SwiftUI
import Testing
@testable import KoeAppCore
@testable import KoeAppUI

/// A window that is never shown. SwiftUI opens a sheet only over a visible window, so this one
/// says that it is, and keeps its sheets transparent.
private final class SheetWindow: NSWindow {
    private weak var latest: NSWindow?
    override var isVisible: Bool { true }
    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        sheet.alphaValue = 0
        super.beginSheet(sheet, completionHandler: completionHandler)
        latest = sheet // not before: a second sheet would have to wait
    }

    /// Stays empty by itself while the window is not really on the screen.
    override var attachedSheet: NSWindow? { latest?.sheetParent === self ? latest : nil }

    init(_ view: some View) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1_120, height: 720), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: view)
    }

    override func close() {
        if let attachedSheet { endSheet(attachedSheet) }
        contentView = nil
        super.close()
    }

    private func turn() {
        contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }

    /// Gives up after a while, and when the test is cancelled.
    func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<200 where !Task.isCancelled {
            turn()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    func rest() async {
        for _ in 0..<10 where !Task.isCancelled {
            turn()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Goes the way of a real key, but only inside this process.
    func press(_ key: String, code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws {
        let window = try #require(attachedSheet)
        NSApplication.shared.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: isRepeat, keyCode: code)))
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct SheetTests {
    // MARK: "Use Bluetooth instead?"

    /// The question over the page of a batch that has stopped.
    private func question() async throws -> (window: SheetWindow, downloads: DownloadModel) {
        let app = AppModel(arguments: ["koe", "--demo=connect", "--download=wifi-stopped"], place: try TestFolder().place)
        let window = SheetWindow(DownloadPanel(downloads: app.downloads, network: SwitchFixture().model))
        await window.rest()
        app.downloads.perform(.useBluetooth)
        #expect(await window.wait { window.attachedSheet != nil })
        return (window, app.downloads)
    }

    @Test(arguments: [false, true]) func escapeDeclinesBluetooth(withPeriod: Bool) async throws {
        let (window, downloads) = try await question()
        defer { window.close() }
        if withPeriod { try window.press(".", code: 47, .command) } else { try window.press("\u{1B}", code: 53) }
        #expect(!downloads.isConfirmingBluetooth && downloads.phase == .paused(.wifiStopped))
        #expect(await window.wait { window.attachedSheet == nil })
        // Asked again, it is asked again.
        downloads.perform(.useBluetooth)
        #expect(await window.wait { window.attachedSheet != nil } && downloads.isConfirmingBluetooth)
    }

    /// AppKit gives Return to the default button. Only a window in front gets that far.
    @Test func returnDeclinesBluetooth() async throws {
        let (window, downloads) = try await question()
        defer { window.close() }
        let standard = try #require(window.attachedSheet?.defaultButtonCell)
        #expect(standard.title == "取消")
        standard.performClick(nil)
        #expect(await window.wait { !downloads.isConfirmingBluetooth && window.attachedSheet == nil })
        #expect(downloads.phase == .paused(.wifiStopped))
    }

    @Test func otherKeysLeaveTheQuestionOpen() async throws {
        let (window, downloads) = try await question()
        defer { window.close() }
        try window.press(".", code: 47)
        try window.press("\u{1B}", code: 53, .option)
        await window.rest()
        #expect(downloads.isConfirmingBluetooth && window.attachedSheet != nil)
    }

    @Test func keysBelongToTheWindowTheyArePressedIn() async throws {
        let (first, asked) = try await question(), (second, alsoAsked) = try await question()
        defer { first.close(); second.close() }
        try first.press("\u{1B}", code: 53)
        #expect(!asked.isConfirmingBluetooth && alsoAsked.isConfirmingBluetooth)
        asked.perform(.useBluetooth)
        #expect(await first.wait { first.attachedSheet != nil })
        await first.rest()
        try second.press(".", code: 47, .command)
        #expect(asked.isConfirmingBluetooth && !alsoAsked.isConfirmingBluetooth)
    }

    /// A window with `QuestionKeys` and a stand-in for the alert over it.
    private func keys(declined: @escaping () -> Void) async throws -> (window: SheetWindow, view: QuestionKeys.MonitorView) {
        let window = SheetWindow(Text("synthetic").background(QuestionKeys(isAsking: true, decline: declined)))
        await window.rest()
        func find(in view: NSView) -> QuestionKeys.MonitorView? {
            view as? QuestionKeys.MonitorView ?? view.subviews.lazy.compactMap(find).first
        }
        let view = try #require(window.contentView.flatMap(find))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        window.beginSheet(panel, completionHandler: nil)
        return (window, view)
    }

    @Test func heldKeyDeclinesOnlyOnce() async throws {
        var count = 0
        let (window, _) = try await keys { count += 1 }
        defer { window.close() }
        try window.press("\u{1B}", code: 53)
        for _ in 0..<3 { try window.press("\u{1B}", code: 53, isRepeat: true) }
        #expect(count == 1)
    }

    @Test func removedQuestionNoLongerListens() async throws {
        var count = 0
        let (window, view) = try await keys { count += 1 }
        defer { window.close() }
        try window.press("\u{1B}", code: 53)
        #expect(count == 1 && view.monitor != nil)
        view.removeFromSuperview()
        #expect(view.monitor == nil)
        try window.press("\u{1B}", code: 53)
        #expect(count == 1)
    }

    // MARK: Quitting

    /// What ⌘Q does, with an answer that always keeps the app running.
    private func quit(_ quitter: AppQuitter) {
        let app = NSApplication.shared, before = app.delegate
        app.delegate = quitter
        app.terminate(nil)
        app.delegate = before
    }

    @Test func quittingAsksOverTheWindowOfTheSwitch() async throws {
        let app = AppModel(.standard, library: StubLibrary([.synthetic("one")])), card = await CardFixture()
        let fixture = SwitchFixture(), hotspot = fixture.hotspot(), quitter = AppQuitter()
        quitter.model = app
        quitter.network = fixture.model
        var questions = 0
        quitter.confirmsQuitting = { questions += 1; return false }
        let window = SheetWindow(MainView(model: app, card: card.model, network: fixture.model, quitter: nil))
        defer { window.close() }
        #expect(await window.wait { app.library.state == .ready })
        await hotspot.gate(.use).close()
        await fixture.offer(hotspot)
        fixture.model.start()
        await hotspot.gate(.use).arrival()
        #expect(await window.wait { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        let prevents = sheet.preventsApplicationTerminationWhenModal, phase = fixture.model.phase
        #expect(!prevents)
        try #require(!fixture.model.canQuit) // otherwise this would end the tests
        // AppKit holds ⌘Q back only for a sheet on the screen, so the value above is what matters here.
        quit(quitter)
        #expect(questions == 1)
        await window.rest()
        #expect(window.attachedSheet === sheet && fixture.model.isPresented && fixture.model.phase == phase)
        #expect(await hotspot.count(.close) == 0)
        await hotspot.gate(.use).open()
        await fixture.settle()
    }

    /// Typing would be lost.
    @Test func titleEditorStillKeepsTheAppOpen() async throws {
        let app = AppModel(.standard, library: StubLibrary([.synthetic("one")])), card = await CardFixture(), network = SwitchFixture()
        let window = SheetWindow(MainView(model: app, card: card.model, network: network.model, quitter: nil))
        defer { window.close() }
        #expect(await window.wait { app.library.state == .ready })
        app.library.renaming = app.library.recording("one")
        #expect(await window.wait { window.attachedSheet != nil })
        let prevents = window.attachedSheet?.preventsApplicationTerminationWhenModal, isPanel = window.attachedSheet is NSPanel
        #expect(prevents == true)
        #expect(!isPanel) // so `QuestionKeys` leaves its keys alone
    }
}
