import AppKit
import Foundation
import Testing
@testable import KoeAppCore

@MainActor @Suite(.timeLimit(.minutes(1))) struct HotspotLoginTests {
    private let store = MemoryCredentialStore()
    private let pasteboard = StubPasteboard()
    private let wait = Gate(closed: true)

    private func model() -> HotspotLoginModel {
        let wait = wait
        return HotspotLoginModel(store: store, pasteboard: pasteboard) { _ in await wait.pass() }
    }
    private func imported() async -> HotspotLoginModel {
        let login = model()
        await login.load(for: SyntheticHotspot.account)
        #expect(login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await login.settle()
        return login
    }

    @Test func importIsStoredForThisCardOnly() async {
        let login = await imported()
        #expect(login.state == .ready && login.name == SyntheticHotspot.name)
        let again = model()
        #expect(again.state == .unknown)
        await again.load(for: SyntheticHotspot.account)
        #expect(again.state == .ready && again.name == SyntheticHotspot.name)
        await again.load(for: "SYNTHETIC-02")
        #expect(again.state == .missing && again.name == nil)
    }

    @Test func wrongEntriesAreNamedAndNotStored() async {
        let login = model()
        await login.load(for: SyntheticHotspot.account)
        #expect(login.save(name: "", phrase: SyntheticHotspot.phrase) == .name)
        #expect(login.save(name: String(repeating: "名", count: 11), phrase: SyntheticHotspot.phrase) == .name) // 33 bytes
        #expect(login.save(name: SyntheticHotspot.name, phrase: "seven77") == .phrase)
        #expect(login.save(name: SyntheticHotspot.name, phrase: String(repeating: "x", count: 64)) == .phrase)
        #expect(login.save(name: SyntheticHotspot.name, phrase: "含有中文的密码文字") == .phrase)
        await login.settle()
        #expect(await store.writes == 0)
        #expect(login.state == .missing)
    }

    @Test func spacesBelongToThePhraseButLineBreaksDoNot() async throws {
        let login = try HotspotLogin.make(name: " a \n", phrase: " spaced out \n").get()
        #expect(login.name == " a " && login.phrase == " spaced out ")
    }

    @Test func phraseIsMaskedUntilAskedFor() async {
        let login = await imported()
        #expect(!login.isRevealed && !login.shownPhrase.contains("synthetic"))
        // The mask must not tell the length either.
        #expect(login.shownPhrase.count != SyntheticHotspot.phrase.count)
        login.toggleReveal()
        #expect(login.shownPhrase == SyntheticHotspot.phrase)
        login.conceal()
        #expect(!login.shownPhrase.contains("synthetic"))
    }

    @Test func copiedPhraseIsClearedAfterAWhile() async {
        let login = await imported()
        login.copyPhrase()
        #expect(pasteboard.text == SyntheticHotspot.phrase && login.notice == .copied)
        await wait.arrival()
        await wait.open()
        await login.clipboardSettled()
        #expect(pasteboard.text == nil && login.notice == nil)
    }

    @Test func laterClipboardContentIsLeftAlone() async {
        let login = await imported()
        login.copyPhrase()
        pasteboard.replace(with: "something else")
        login.clearClipboard()
        #expect(pasteboard.text == "something else")
    }

    // A clipboard of its own, not the one of this Mac.
    @Test func copiedPhraseCarriesItsMarks() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pasteboard = SystemPasteboard(board)
        let count = pasteboard.put(SyntheticHotspot.phrase)
        #expect(board.pasteboardItems?.count == 1)
        #expect(board.string(forType: .string) == SyntheticHotspot.phrase)
        for mark in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            #expect(board.types?.contains(NSPasteboard.PasteboardType(mark)) == true)
        }
        pasteboard.clear(ifStill: count - 1)
        #expect(board.string(forType: .string) != nil)
        pasteboard.clear(ifStill: count)
        #expect(board.string(forType: .string) == nil)
    }

    @Test func refusedKeychainIsReported() async {
        let login = model()
        await login.load(for: SyntheticHotspot.account)
        await store.set(failsWrites: true)
        #expect(login.save(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) == nil)
        await login.settle()
        #expect(login.state == .missing && login.notice == .notSaved)
        await store.set(failsReads: true)
        await login.load(for: SyntheticHotspot.account)
        #expect(login.state == .unreadable) // not "nothing stored"
        await store.set(failsReads: false)
        login.reload()
        await login.settle()
        #expect(login.state == .missing)
    }

    @Test func loginNeverPrintsItself() async throws {
        let login = try HotspotLogin.make(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase).get()
        var dumped = ""
        dump(login, to: &dumped)
        let text = "\(login)" + String(reflecting: login) + dumped
        #expect(!text.lowercased().contains("synthetic"))
    }
}
