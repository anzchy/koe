import Foundation
import Observation

/// Waits for a time. Ends early, without an error, when the task is cancelled.
typealias Pause = @Sendable (Duration) async -> Void

public enum HotspotLoginState: Sendable { case unknown, missing, ready, unreadable }
public enum HotspotLoginNotice: Sendable { case copied, notSaved }

/// The hotspot's name and password, which the user needs for the Wi-Fi menu. They are
/// stored in the keychain only.
@MainActor @Observable public final class HotspotLoginModel {
    /// Long enough to paste it into the system's question.
    static let clipboardTime = Duration.seconds(60)

    public private(set) var state: HotspotLoginState = .unknown
    public private(set) var notice: HotspotLoginNotice?
    public private(set) var isRevealed = false
    private var login: HotspotLogin?
    @ObservationIgnored private var account: String?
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
    /// The mask has a fixed length, so it does not tell how long the password is.
    public var shownPhrase: String { isRevealed ? login?.phrase ?? "" : String(repeating: "•", count: 10) }

    /// Each card has its own entry; `account` is its verified serial number.
    func load(for account: String) async {
        self.account = account
        state = .unknown
        login = nil
        notice = nil
        isRevealed = false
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

    func isReady(for account: String) -> Bool { state == .ready && self.account == account }

    public func reload() {
        guard let account, state == .unreadable else { return }
        start { await self.load(for: account) }
    }

    /// Returns what is wrong with the entry, and then stores nothing.
    public func save(name: String, phrase: String) -> HotspotLoginProblem? {
        guard let account else { return nil }
        switch HotspotLogin.make(name: name, phrase: phrase) {
        case .failure(let problem): return problem
        case .success(let new):
            notice = nil
            start {
                do {
                    try await self.store.write(new.stored, .hotspot, account: account)
                    guard self.account == account else { return }
                    self.login = new
                    self.state = .ready
                } catch {
                    guard self.account == account else { return }
                    self.notice = .notSaved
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
