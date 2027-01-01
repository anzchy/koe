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

    // MARK: Entering it again

    private func stored(_ account: String = SyntheticHotspot.account) async throws -> HotspotLogin? {
        try await store.read(.hotspot, account: account).flatMap(HotspotLogin.from)
    }
    private func enterNew(_ login: HotspotLoginModel) -> HotspotLoginProblem? {
        login.save(name: SyntheticHotspot.newName, phrase: SyntheticHotspot.newPhrase)
    }

    @Test func newLoginReplacesOnlyThatOfThisCard() async throws {
        let other = try HotspotLogin.make(name: "Synthetic-Other", phrase: "synthetic other").get()
        let transport = CredentialValue(Data("synthetic transport".utf8))
        try await store.write(other.stored, .hotspot, account: "SYNTHETIC-02")
        try await store.write(transport, .transport, account: CardVault.transportAccount)
        try await store.write(transport, .cardKey, account: SyntheticHotspot.account)
        let login = await imported()
        login.toggleReveal()
        login.copyPhrase()
        login.edit()
        #expect(login.isEditing && !login.isUsable && !login.isRevealed)
        #expect(enterNew(login) == nil)
        await login.settle()
        #expect(login.isUsable && login.name == SyntheticHotspot.newName && login.notice == .replaced)
        #expect(pasteboard.text == nil) // the earlier password would only fail again
        #expect(try await stored()?.phrase == SyntheticHotspot.newPhrase)
        #expect(try await stored("SYNTHETIC-02") == other)
        #expect(try await store.read(.transport, account: CardVault.transportAccount) == transport)
        #expect(try await store.read(.cardKey, account: SyntheticHotspot.account) == transport)
    }

    @Test func cancelledEntryKeepsTheStoredLogin() async throws {
        let login = await imported(), writes = await store.writes
        login.edit()
        #expect(login.save(name: SyntheticHotspot.newName, phrase: "short") == .phrase)
        #expect(login.isEditing)
        login.cancelEditing()
        await login.settle()
        #expect(login.isUsable && login.notice == .kept && login.name == SyntheticHotspot.name)
        #expect(await store.writes == writes)
        #expect(enterNew(login) == nil) // nobody asks any more
        await login.settle()
        #expect(try await stored()?.phrase == SyntheticHotspot.phrase)
    }

    @Test func refusedReplacementKeepsTheStoredLogin() async throws {
        let login = await imported()
        await store.set(failsWrites: true)
        login.edit()
        #expect(enterNew(login) == nil)
        await login.settle()
        #expect(login.notice == .notReplaced && login.isEditing && login.name == SyntheticHotspot.name)
        login.cancelEditing()
        #expect(login.isUsable)
        login.copyPhrase()
        #expect(pasteboard.text == SyntheticHotspot.phrase)
        #expect(try await stored()?.phrase == SyntheticHotspot.phrase)
    }

    // The system may ask the user, and nothing is known before the answer.
    @Test func nothingIsReplacedBeforeTheKeychainAnswers() async {
        let login = await imported(), writes = await store.writes
        await store.hold(.write)
        login.edit()
        #expect(enterNew(login) == nil)
        await arrival()
        #expect(login.isSaving && !login.isUsable && login.name == SyntheticHotspot.name)
        login.cancelEditing() // too late
        #expect(login.isEditing && login.notice == nil)
        #expect(enterNew(login) == nil) // not a second time
        // Reading now would find the earlier login. A slow Mac can only make this easier to pass.
        let reads = await store.reads
        let loading = Task { await login.load(for: SyntheticHotspot.account) }
        for _ in 0..<50 where await store.reads == reads { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(await store.reads == reads && login.state == .unknown)
        await store.release()
        await loading.value
        #expect(login.isUsable && login.name == SyntheticHotspot.newName)
        #expect(await store.writes == writes + 1)
    }

    /// Ends by itself if nothing is ever written.
    private func arrival() async {
        for _ in 0..<1_000 where await store.waiting == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await store.waiting == 1)
    }

    @Test(arguments: HotspotLoginLock.allCases) func lockedLoginIsNotReplaced(lock: HotspotLoginLock) async {
        let login = await imported(), writes = await store.writes
        login.findLock = { lock }
        login.edit()
        #expect(!login.isEditing)
        login.findLock = { nil }
        login.edit()
        login.findLock = { lock } // while the form is open
        #expect(enterNew(login) == nil)
        await login.settle()
        #expect(await store.writes == writes)
        #expect(login.name == SyntheticHotspot.name && login.isEditing)
    }

    @Test func stateNeverNamesThePassword() async {
        let login = await imported()
        login.edit()
        _ = enterNew(login)
        await login.settle()
        var dumped = ""
        dump(login, to: &dumped)
        #expect(!dumped.contains(SyntheticHotspot.phrase)) // also part of the new one
        for notice in HotspotLoginNotice.allCases { #expect(!notice.text.contains(SyntheticHotspot.phrase)) }
    }

    @Test func loginNeverPrintsItself() async throws {
        let login = try HotspotLogin.make(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase).get()
        var dumped = ""
        dump(login, to: &dumped)
        let text = "\(login)" + String(reflecting: login) + dumped
        #expect(!text.lowercased().contains("synthetic"))
    }
}
