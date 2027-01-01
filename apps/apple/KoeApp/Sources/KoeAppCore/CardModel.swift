import Foundation
import KoeDownload
import KoeSession
import KoeTransport
import Observation

/// The connection to one recording card, and the secrets it needs.
///
/// Nothing is scanned or connected until the user asks for it. A typed key is kept
/// in memory only while it is being tried, and is stored after the card accepted it.
@MainActor @Observable public final class CardModel {
    public private(set) var phase: CardPhase
    /// The result of the latest scan.
    public private(set) var cards: [NearbyCard]
    public private(set) var selected: NearbyCard?
    public private(set) var savedCards: [SavedCard] = []
    public private(set) var transport: TransportState = .unknown
    public private(set) var notice: CardNotice?
    public let isDemo: Bool

    private struct Attempt {
        /// `nil` until the card of a replacement was found nearby.
        var card: NearbyCard?
        /// `nil` when the stored key is used.
        let typed: CardSecret?
        let saved: SavedCard?
        var isReplacement: Bool { typed != nil && saved != nil }
    }

    @ObservationIgnored private let radio: any BluetoothRadio
    @ObservationIgnored private let vault: CardVault
    /// One for each scan, because a session keeps to the first card it has verified.
    @ObservationIgnored private var access: BluetoothCardAccess?
    /// Whether `access` can still connect to `cards` without another scan.
    @ObservationIgnored private var canConnect = false
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var unsaved: CardRecord?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var watcher: Task<Void, Never>?

    init(radio: any BluetoothRadio, store: any CredentialStore, isDemo: Bool = false,
         phase: CardPhase = .idle, cards: [NearbyCard] = []) {
        self.radio = radio
        vault = CardVault(store: store)
        self.isDemo = isDemo
        self.phase = phase
        self.cards = cards
        selected = cards.first
    }

    /// The real card and keychain, or the simulated ones in demo mode. Touches neither yet.
    public static func from(arguments: [String]) -> CardModel {
        #if DEBUG
        if let demo = DemoCards.model(arguments: arguments) { return demo }
        #endif
        return CardModel(radio: CoreBluetoothRadio(), store: KeychainCredentialStore())
    }

    public var isBusy: Bool { phase == .scanning || phase == .connecting }
    public var connectedCard: ConnectedCard? {
        if case .connected(let card) = phase { card } else { nil }
    }

    // MARK: Stored values

    /// Reads what was saved earlier. Called when a card page appears.
    public func load() {
        guard transport == .unknown else { return }
        start { await self.readSaved() }
    }

    private func readSaved() async {
        do {
            let isImported = try await vault.transport() != nil
            savedCards = try await vault.cards()
            transport = isImported ? .ready : .missing
            if phase == .problem(.keychainUnreadable) { phase = .idle }
        } catch { phase = .problem(.keychainUnreadable) }
    }

    /// Returns false, and does nothing, if the format is wrong.
    @discardableResult public func importTransport(_ input: String) -> Bool {
        guard !isBusy, let secret = CardSecret(input) else { return false }
        notice = nil
        start {
            do {
                try await self.vault.save(transport: secret)
                self.transport = .ready
                self.notice = .transportSaved
            } catch { self.notice = .transportNotSaved }
        }
        return true
    }

    private func save(_ record: CardRecord) async {
        let replaces = savedCards.contains { $0.serial == record.card.serial }
        do {
            try await vault.save(record)
            unsaved = nil
            savedCards = (savedCards.filter { $0.serial != record.card.serial } + [record.card]).sorted { $0.name < $1.name }
            if connectedCard != nil { notice = replaces ? .keyReplaced : .keySaved }
        } catch {
            guard connectedCard != nil else { return }
            unsaved = record
            notice = replaces ? .newKeyNotSaved : .keyNotSaved
        }
    }

    public func retrySave() {
        guard connectedCard != nil, let unsaved else { return }
        start { await self.save(unsaved) }
    }

    // MARK: Connecting

    public func scan() {
        guard transport == .ready, !isBusy, connectedCard == nil else { return }
        cards = []
        selected = nil
        attempt = nil
        notice = nil
        phase = .scanning
        start {
            guard await self.findCards() else { return }
            self.selected = self.cards.count == 1 ? self.cards[0] : nil
            self.phase = .choosing
        }
    }

    /// Highlights a card. Nothing is sent to it.
    public func select(_ card: NearbyCard) {
        guard !isBusy, connectedCard == nil, cards.contains(card), card != selected else { return }
        selected = card
        attempt = nil
        notice = nil
        phase = .choosing
    }

    /// Uses the stored key of the selected card, or asks for one.
    public func connectSelected() {
        guard !isBusy, connectedCard == nil, let selected else { return }
        notice = nil
        guard let marker = selected.marker else { phase = .problem(.unverifiedFirmware); return }
        guard let saved = savedCards.first(where: { $0.marker == marker }) else { phase = .enteringKey; return }
        connect(Attempt(card: selected, typed: nil, saved: saved))
    }

    /// Returns false, and sends nothing, if the format is wrong.
    @discardableResult public func submitKey(_ input: String) -> Bool {
        guard phase == .enteringKey, let selected, let key = CardSecret(input) else { return false }
        connect(Attempt(card: selected, typed: key, saved: savedCards.first { $0.marker == selected.marker }))
        return true
    }

    /// Ends the current connection, then tries the new key with the same card. The
    /// stored key is replaced only after the card accepted the new one.
    @discardableResult public func replaceKey(of saved: SavedCard, with input: String) -> Bool {
        guard transport == .ready, !isBusy, let key = CardSecret(input) else { return false }
        cards = []
        selected = nil
        connect(Attempt(card: nil, typed: key, saved: saved))
        return true
    }

    private func connect(_ attempt: Attempt) {
        self.attempt = attempt
        notice = nil
        phase = attempt.card == nil ? .scanning : .connecting
        start { await self.run(attempt) }
    }

    private func run(_ attempt: Attempt) async {
        var attempt = attempt
        await closeSession()
        guard !Task.isCancelled else { return }
        if attempt.card == nil || !canConnect {
            phase = .scanning
            guard await findCards() else { return }
        }
        guard !Task.isCancelled, let access else { return }
        guard let card = attempt.card ?? cards.first(where: { $0.marker != nil && $0.marker == attempt.saved?.marker }) else {
            fail(ConnectionIssue.noDevice)
            return
        }
        attempt.card = card
        self.attempt = attempt
        selected = card
        phase = .connecting
        do {
            let stored = try await vault.transport()
            guard !Task.isCancelled else { return }
            guard let transport = stored else {
                self.transport = .missing
                self.attempt = nil
                phase = .idle
                return
            }
            var key = attempt.typed
            if key == nil, let saved = attempt.saved { key = try await vault.key(for: saved) }
            guard !Task.isCancelled else { return }
            guard let key else { phase = .enteringKey; return }
            let session = try await open(access, card, key: key, transport: transport)
            guard !Task.isCancelled else { await closeAccess(); return }
            guard case .verifiedSerial(let serial) = session.identity, attempt.saved == nil || attempt.saved?.serial == serial else {
                await closeAccess()
                throw ConnectionIssue.identityChanged
            }
            self.attempt = nil
            phase = .connected(ConnectedCard(name: card.name, firmware: session.firmware.advertisementVersion))
            watch(access)
            if attempt.typed != nil, let marker = card.marker {
                await save(CardRecord(card: SavedCard(serial: serial, name: card.name, marker: marker), key: key))
            }
        } catch { fail(error) }
    }

    private func findCards() async -> Bool {
        await closeAccess()
        guard !Task.isCancelled else { return false }
        do {
            let access = try BluetoothCardAccess(radio: radio)
            self.access = access
            let found = try await access.discover()
            guard !Task.isCancelled else { return false }
            cards = found.map(NearbyCard.init)
            canConnect = true
            return true
        } catch { fail(error); return false }
    }

    // After a lost connection KoeKit clears the old keys in the background and
    // answers "busy" for that moment.
    private func open(_ access: BluetoothCardAccess, _ card: NearbyCard, key: CardSecret, transport: CardSecret) async throws -> SessionContext {
        for _ in 0..<20 {
            do { return try await access.connect(card.id, device: key.text, transport: transport.text) }
            catch ConnectionIssue.busy { try await Task.sleep(for: .milliseconds(50)) }
        }
        throw ConnectionIssue.busy
    }

    private func fail(_ error: any Error) {
        guard !Task.isCancelled else { return } // `cancel` has already set the phase
        let problem = CardProblem(error)
        if attempt?.isReplacement == true { notice = .oldKeyKept }
        switch problem.action {
        case .reconnect: break // the same try can be repeated
        case .scanAgain, .openBluetoothSettings, .openPrivacySettings: canConnect = false
        default: attempt = nil
        }
        phase = .problem(problem)
    }

    private func watch(_ access: BluetoothCardAccess) {
        watcher = Task { [weak self] in
            for await state in await access.sessions.states() {
                guard !Task.isCancelled else { return }
                if case .failed(let issue) = state {
                    self?.unsaved = nil
                    self?.notice = nil
                    self?.fail(issue)
                    return
                }
            }
        }
    }

    // MARK: Ending and recovering

    /// Stops what is going on and returns to the state before connecting.
    public func cancel() {
        guard connectedCard == nil else { return }
        let wasBusy = isBusy
        notice = attempt?.isReplacement == true ? .oldKeyKept : nil
        attempt = nil
        phase = cards.isEmpty ? .idle : .choosing
        if wasBusy { start { await self.closeSession() } }
    }

    public func disconnect() {
        guard connectedCard != nil else { return }
        unsaved = nil
        notice = .disconnected
        phase = cards.isEmpty ? .idle : .choosing
        start { await self.closeAccess() }
    }

    /// The step offered for a problem. Opening System Settings is left to the view.
    public func perform(_ action: CardAction) {
        guard case .problem = phase else { return }
        switch action {
        case .openBluetoothSettings, .openPrivacySettings: break
        case .scanAgain:
            if let attempt { connect(attempt) } else { scan() }
        case .reconnect:
            if let attempt { connect(attempt) } else { connectSelected() }
        case .editKey:
            notice = nil
            phase = .enteringKey
        case .chooseAnother:
            notice = nil
            selected = nil
            phase = cards.isEmpty ? .idle : .choosing
        case .readAgain:
            start { await self.readSaved() }
        }
    }

    private func closeSession() async {
        guard let access, (try? await access.sessions.currentSession()) != nil else { return }
        await closeAccess()
    }

    private func closeAccess() async {
        watcher?.cancel()
        watcher = nil
        canConnect = false
        let access = access
        self.access = nil
        await access?.disconnect()
    }

    /// Cancels the running step and begins the next one after it has ended.
    private func start(_ step: @escaping @MainActor () async -> Void) {
        let previous = work
        previous?.cancel()
        work = Task {
            _ = await previous?.value
            await step()
        }
    }

    /// Waits until the steps started so far have ended.
    func settle() async { _ = await work?.value }
}
