import Foundation
import Observation

/// Waits for a time. Ends early, without an error, when the task is cancelled.
typealias Pause = @Sendable (Duration) async -> Void

public enum HotspotLoginState: Sendable { case unknown, missing, ready, unreadable }
public enum HotspotLoginNotice: CaseIterable, Sendable {
    case copied, saved, notSaved
    /// A stored login was entered again.
    case replaced, notReplaced, kept
}
/// Why the login cannot be replaced now.
public enum HotspotLoginLock: CaseIterable, Sendable { case switching, transferring }

/// The hotspot's name and password, which the user needs for the Wi-Fi menu. They are
/// stored in the keychain only. Entering them again replaces them once the keychain has
/// accepted the new ones; until then the earlier ones stay as they are.
@MainActor @Observable public final class HotspotLoginModel {
    /// Long enough to paste it into the system's question.
    static let clipboardTime = Duration.seconds(60)

    public private(set) var state: HotspotLoginState = .unknown { didSet { if state == .unreadable { results += 1 } } }
    public private(set) var notice: HotspotLoginNotice? { didSet { if notice != nil { results += 1 } } }
    /// Counts what is read, because the same can come again.
    private(set) var results = 0
    public private(set) var isRevealed = false
    /// The user is entering the login, or entering it again.
    public private(set) var isEditing = false
    /// The keychain has not answered yet.
    public private(set) var isSaving = false
    private var login: HotspotLogin?
    private var account: String?
    /// Set by whoever uses the login.
    @ObservationIgnored var findLock: @MainActor () -> HotspotLoginLock? = { nil }
    @ObservationIgnored private let store: any CredentialStore
    @ObservationIgnored private let pasteboard: any SecretPasteboard
    @ObservationIgnored private let pause: Pause
    @ObservationIgnored private var work: Task<Void, Never>?
    /// The copy that is still in the clipboard, and the task that removes it.
    @ObservationIgnored private var copied: Int?
    @ObservationIgnored private var clearing: Task<Void, Never>?

    init(store: any CredentialStore, pasteboard: any SecretPasteboard, pause: @escaping Pause) {
        self.store = store
        self.pasteboard = pasteboard
        self.pause = pause
    }

    public var name: String? { login?.name }
    public var lock: HotspotLoginLock? { findLock() }
    /// Stored, and not about to be replaced.
    public var isUsable: Bool { state == .ready && !isEditing && !isSaving }
    /// The mask has a fixed length, so it does not tell how long the password is.
    public var shownPhrase: String { isRevealed ? login?.phrase ?? "" : String(repeating: "•", count: 10) }

    /// Each card has its own entry; `account` is its verified serial number.
    func load(for account: String) async {
        self.account = account
        forget()
        await work?.value // what is being written may be this card's login
        await read(account)
    }

    private func forget() {
        state = .unknown
        login = nil
        notice = nil
        isRevealed = false
        isEditing = false
    }

    private func read(_ account: String) async {
        do {
            let found = try await store.read(.hotspot, account: account).flatMap(HotspotLogin.from)
            guard self.account == account else { return }
            login = found
            state = found == nil ? .missing : .ready
        } catch {
            guard self.account == account else { return }
            state = .unreadable
        }
    }

    func isLoaded(for account: String) -> Bool { self.account == account }
    func isReady(for account: String) -> Bool { state == .ready && isLoaded(for: account) }

    public func reload() {
        guard let account, state == .unreadable else { return }
        start {
            guard self.account == account else { return }
            self.forget()
            await self.read(account)
        }
    }

    /// Asks for the login of this card, also if there is one. Changes nothing stored.
    public func edit() {
        guard lock == nil, !isSaving, state == .ready || state == .missing else { return }
        isEditing = true
        isRevealed = false
        notice = nil
    }

    /// The user keeps what was there.
    public func cancelEditing() {
        guard isEditing, !isSaving else { return }
        endEditing()
        if state == .ready { notice = .kept }
    }

    /// The form goes away without an answer. What is being written is not stopped.
    func endEditing() {
        guard !isSaving else { return }
        isEditing = false
        if notice != .copied { notice = nil }
    }

    /// Returns what is wrong with the entry, and then stores nothing. Also does nothing while
    /// there is a `lock`, or when nobody asked for an entry.
    public func save(name: String, phrase: String) -> HotspotLoginProblem? {
        guard let account, lock == nil, !isSaving, isEditing || state == .missing else { return nil }
        switch HotspotLogin.make(name: name, phrase: phrase) {
        case .failure(let problem): return problem
        case .success(let new):
            let replaces = state == .ready
            notice = nil
            isSaving = true
            start {
                defer { self.isSaving = false }
                do {
                    try await self.store.write(new.stored, .hotspot, account: account)
                    guard self.account == account else { return }
                    self.clearClipboard() // the earlier password is of no use any more
                    self.login = new
                    self.state = .ready
                    self.isEditing = false
                    self.notice = replaces ? .replaced : .saved
                } catch {
                    guard self.account == account else { return }
                    self.notice = replaces ? .notReplaced : .notSaved
                }
            }
            return nil
        }
    }

    public func toggleReveal() { isRevealed.toggle() }
    public func conceal() { isRevealed = false }

    public func copyPhrase() {
        guard let login else { return }
        clearing?.cancel()
        copied = pasteboard.put(login.phrase)
        notice = .copied
        clearing = Task { [pause] in
            await pause(Self.clipboardTime)
            guard !Task.isCancelled else { return }
            self.clearClipboard()
        }
    }

    /// Takes the password back, unless something else was copied since.
    func clearClipboard() {
        guard let copied else { return }
        clearing?.cancel()
        pasteboard.clear(ifStill: copied)
        self.copied = nil
        if notice == .copied { notice = nil }
    }

    private func start(_ step: @escaping @MainActor () async -> Void) {
        let previous = work
        work = Task {
            await previous?.value
            await step()
        }
    }

    func settle() async { await work?.value }
    func clipboardSettled() async { await clearing?.value }
}
