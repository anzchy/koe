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
    public private(set) var notice: CardNotice? {
        didSet {
            if notice != nil { notices += 1 }
            if let notice, notice.isFromKeychain { answer = KeychainAnswer(notice: notice, number: notices) }
        }
    }
    /// Counts the notices, because the same one can come again.
    private var notices = 0
    /// The latest one, also when another notice has taken its place.
    private var answer: KeychainAnswer?
    /// The card has accepted a typed key, and the keychain has not answered yet.
    private var isSavingKey = false
    public let isDemo: Bool
    /// The main window is open and has `moment` read. Otherwise the settings do.
    public var isReadByMainWindow = false
    /// A download uses this connection until it has ended.
    public private(set) var isDownloading: Bool
    /// The recordings on the connected card.
    public let list: CardListModel

    private struct Attempt {
        /// `nil` until the card of a replacement was found nearby.
        var card: NearbyCard?
        /// `nil` when the stored key is used.
        let typed: CardSecret?
        let saved: SavedCard?
        var isReplacement: Bool { typed != nil && saved != nil }
    }

    /// Shared by every `access`, because it knows whether an earlier one still holds the card.
    @ObservationIgnored private let radio: LimitedClosingRadio
    @ObservationIgnored private let vault: CardVault
    /// Tells KoeKit about the copies in the library. The same one for every connection.
    @ObservationIgnored private let candidates: any CandidateInventory
    /// One for each scan.
    @ObservationIgnored private var access: BluetoothCardAccess?
    /// The card `access` was used for. KoeKit keeps to the first card it has verified and
    /// refuses every other one, so another card needs a new `access`.
    @ObservationIgnored private var boundCard: NearbyCard.ID?
    /// Whether `access` can still connect to `cards` without another scan.
    @ObservationIgnored private var canConnect = false
    @ObservationIgnored private var attempt: Attempt?
    /// Accepted by the connected card, but refused by the keychain.
    private var unsaved: CardRecord?
    @ObservationIgnored private var isReadingSaved = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var watcher: Task<Void, Never>?

    init(radio: any BluetoothRadio, store: any CredentialStore, library: (any CardCopySource)? = nil,
         candidates: any CandidateInventory = SuppliedCandidateInventory(), isDemo: Bool = false,
         phase: CardPhase = .idle, cards: [NearbyCard] = [], isDownloading: Bool = false) {
        self.radio = radio as? LimitedClosingRadio ?? LimitedClosingRadio(radio)
        self.candidates = candidates
        vault = CardVault(store: store)
        list = CardListModel(copies: library)
        self.isDemo = isDemo
        self.phase = phase
        self.cards = cards
        self.isDownloading = isDownloading
        selected = cards.first
    }

    /// The real card and keychain, or the simulated ones in demo mode. Touches neither yet.
    /// What was downloaded comes from the library that `app` has opened.
    public static func from(arguments: [String], app: AppModel) -> CardModel {
        from(arguments: arguments, copies: app.cardCopies, candidates: app.downloads.candidates)
    }

    static func from(arguments: [String], copies: (any CardCopySource)? = nil,
                     candidates: any CandidateInventory = SuppliedCandidateInventory()) -> CardModel {
        #if DEBUG
        if let demo = DemoCards.model(arguments: arguments, copies: copies) { return demo }
        #endif
        return CardModel(radio: CoreBluetoothRadio(), store: KeychainCredentialStore(), library: copies, candidates: candidates)
    }

    public var isBusy: Bool { phase == .scanning || phase == .connecting }
    public var connectedCard: ConnectedCard? {
        if case .connected(let card) = phase { card } else { nil }
    }
    /// Whether a verified key is still in memory and can be written again.
    public var canRetrySave: Bool { unsaved != nil }
    public var moment: CardMoment {
        CardMoment(phase: phase, notice: notice, notices: notices, answer: answer, isSavingKey: isSavingKey,
                   isDownloading: isDownloading)
    }
    private var restingPhase: CardPhase { cards.isEmpty ? .idle : .choosing }

    // MARK: Stored values

    /// Reads what was saved earlier. Called when a card page appears, also by two at once.
    public func load() {
        guard transport == .unknown, !isReadingSaved else { return }
        isReadingSaved = true
        start { await self.readSaved() }
    }

    private func readSaved() async {
        defer { isReadingSaved = false }
        do {
            let isImported = try await vault.transport() != nil
            let found = try await vault.cards()
            guard !Task.isCancelled else { return }
            savedCards = found
            transport = isImported ? .ready : .missing
            if phase == .problem(.keychainUnreadable) { phase = restingPhase }
        } catch {
            guard !Task.isCancelled else { return }
            phase = .problem(.keychainUnreadable)
        }
    }

    /// Returns false, and does nothing, if the format is wrong. Waits for `load`, which
    /// it would otherwise cancel before the saved cards were read.
    @discardableResult public func importTransport(_ input: String) -> Bool {
        guard !isBusy, transport != .unknown, let secret = CardSecret(input) else { return false }
        notice = nil
        start {
            do {
                try await self.vault.save(transport: secret)
                guard !Task.isCancelled else { return }
                self.transport = .ready
                self.notice = .transportSaved
            } catch {
                guard !Task.isCancelled else { return }
                self.notice = .transportNotSaved
            }
        }
        return true
    }

    private func save(_ record: CardRecord) async {
        let replaces = savedCards.contains { $0.serial == record.card.serial }
        do {
            try await vault.save(record)
            isSavingKey = false
            unsaved = nil
            savedCards = (savedCards.filter { $0.serial != record.card.serial } + [record.card]).sorted { $0.name < $1.name }
            if connectedCard != nil { notice = replaces ? .keyReplaced : .keySaved }
        } catch {
            isSavingKey = false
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
        guard transport == .ready, !isBusy, !isDownloading, let key = CardSecret(input) else { return false }
        cards = []
        selected = nil
        // At once, as in `disconnect`.
        let closing: Task<Void, Never> = Task { [access = releaseAccess()] in await access?.disconnect() }
        connect(Attempt(card: nil, typed: key, saved: saved), after: closing)
        return true
    }

    private func connect(_ attempt: Attempt, after closing: Task<Void, Never>? = nil) {
        endConnection()
        self.attempt = attempt
        notice = nil
        phase = needsScan(attempt) ? .scanning : .connecting
        start {
            await closing?.value
            await self.run(attempt)
        }
    }

    private func needsScan(_ attempt: Attempt) -> Bool {
        guard canConnect, let card = attempt.card else { return true }
        return boundCard != nil && boundCard != card.id
    }

    /// The card to connect to, taken from the latest scan only.
    private func target(of attempt: Attempt) -> NearbyCard? {
        if let id = attempt.card?.id { return cards.first { $0.id == id } }
        guard let marker = attempt.saved?.marker else { return nil }
        return cards.first { $0.marker == marker }
    }

    private func run(_ attempt: Attempt) async {
        var attempt = attempt
        await closeSession()
        guard !Task.isCancelled else { return }
        if needsScan(attempt) {
            phase = .scanning
            guard await findCards() else { return }
            attempt.card = target(of: attempt)
            guard attempt.card != nil else {
                selected = nil
                fail(ConnectionIssue.noDevice)
                return
            }
        }
        guard let access, let card = attempt.card else { return }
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
            boundCard = card.id // before trying: KoeKit may verify the card and still report a failure
            let session = try await open(access, card, key: key, transport: transport)
            guard !Task.isCancelled else { await closeAccess(); return }
            guard case .verifiedSerial(let serial) = session.identity, attempt.saved == nil || attempt.saved?.serial == serial else {
                await closeAccess()
                throw ConnectionIssue.identityChanged
            }
            self.attempt = nil
            isSavingKey = attempt.typed != nil && card.marker != nil
            phase = .connected(ConnectedCard(name: card.name, firmware: session.firmware.advertisementVersion, serial: serial))
            list.begin(with: access)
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
            let access = try BluetoothCardAccess(radio: radio, inventory: candidates)
            self.access = access
            let found = try await access.discover()
            guard !Task.isCancelled else { return false }
            cards = found.map(NearbyCard.init)
            canConnect = true
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            if error as? ConnectionIssue == .noDevice {
                cards = []
                selected = nil
            }
            fail(error, whileScanning: true)
            return false
        }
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

    private func fail(_ error: any Error, whileScanning: Bool = false) {
        guard !Task.isCancelled else { return } // `cancel` has already set the phase
        fail(CardProblem(error, whileScanning: whileScanning))
    }

    private func fail(_ problem: CardProblem) {
        if attempt?.isReplacement == true { notice = .oldKeyKept }
        switch problem.action {
        case .reconnect: break // the same try can be repeated
        case .scanAgain, .openBluetoothSettings, .openPrivacySettings: canConnect = false
        case .chooseAnother:
            canConnect = false
            attempt = nil
        case .editKey, .readAgain: attempt = nil
        }
        phase = .problem(problem)
    }

    private func watch(_ access: BluetoothCardAccess) {
        watcher = Task { [weak self] in
            for await state in await access.sessions.states() {
                guard !Task.isCancelled else { return }
                if case .failed(let issue) = state {
                    // KoeKit ends the connection when a read fails, and keeps the reason.
                    let failure = await access.readFailure()
                    guard !Task.isCancelled else { return }
                    self?.connectionLost(CardProblem(lost: issue, reading: failure), of: access)
                    return
                }
            }
        }
    }

    /// Called at once when leaving the connected state, before the link is closed.
    private func endConnection() {
        unsaved = nil
        list.end()
        watcher?.cancel()
        watcher = nil
    }

    private func connectionLost(_ problem: CardProblem, of ended: BluetoothCardAccess) {
        guard ended === access, connectedCard != nil else { return }
        unsaved = nil
        list.end()
        notice = nil
        fail(problem)
    }

    // MARK: Ending and recovering

    /// Stops what is going on and returns to the state before connecting.
    public func cancel() {
        guard connectedCard == nil else { return }
        let wasBusy = isBusy
        notice = attempt?.isReplacement == true ? .oldKeyKept : nil
        attempt = nil
        phase = restingPhase
        if wasBusy { start { await self.closeSession() } }
    }

    public func disconnect() {
        guard connectedCard != nil, !isDownloading else { return }
        // At once: the running step may be waiting for an answer to the keychain's question.
        let closing = Task { [access = releaseAccess()] in await access?.disconnect() }
        notice = .disconnected
        phase = restingPhase
        start { await closing.value }
    }

    // MARK: Downloading

    /// Lends the connection to a download. The list stays visible, but is not read again.
    /// Until `handOver`, losing the connection is a problem here as well.
    func beginDownload() -> BluetoothCardAccess? {
        guard connectedCard != nil, !isDownloading, let access else { return nil }
        isDownloading = true
        list.lock()
        return access
    }

    /// Whether the card is still connected, and through this connection.
    func holds(_ lent: BluetoothCardAccess) -> Bool { lent === access && connectedCard != nil }

    /// Like `holds`, but asks KoeKit: a failed read can arrive here before the news that it
    /// ended the connection. A loss that was not heard of yet is shown at once.
    func stillHolds(_ lent: BluetoothCardAccess) async -> Bool {
        let state = await lent.sessions.status(), reading = await lent.readFailure()
        guard holds(lent) else { return false }
        if case .failed(let issue) = state {
            connectionLost(CardProblem(lost: issue, reading: reading), of: lent)
        } else if let reading { // KoeKit closes the connection whenever a read fails
            connectionLost(CardProblem(lost: .interrupted, reading: reading), of: lent)
        }
        return holds(lent)
    }

    /// From the first transfer on, KoeKit replaces this connection with its own ones, and
    /// the session reports that it has ended. That is not a lost connection, so nobody
    /// listens any more; the download reports its own problems. `false` if the connection
    /// was lost before, also if there is a newer one.
    func handOver(_ lent: BluetoothCardAccess) -> Bool {
        guard isDownloading, holds(lent) else { return false }
        watcher?.cancel()
        watcher = nil
        return true
    }

    /// The download has closed the connection, also if that was lost before: connecting again
    /// needs a new scan. A newer connection is left alone.
    func endDownload(over ended: BluetoothCardAccess) {
        isDownloading = false
        guard ended === access else { return }
        let wasConnected = connectedCard != nil
        _ = releaseAccess()
        guard wasConnected else { return } // the problem stays on the page
        notice = .downloadEnded
        phase = restingPhase
    }

    /// The download still has to close the lost connection, which must not be used again.
    public func canPerform(_ action: CardAction) -> Bool { action != .reconnect || !isDownloading }

    /// The step offered for a problem. Opening System Settings is left to the view.
    public func perform(_ action: CardAction) {
        guard case .problem = phase, canPerform(action) else { return }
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
            phase = restingPhase
        case .readAgain:
            start { await self.readSaved() }
        }
    }

    private func closeSession() async {
        guard let access, (try? await access.sessions.currentSession()) != nil else { return }
        await closeAccess()
    }

    private func closeAccess() async { await releaseAccess()?.disconnect() }

    /// Gives up `access`, so that no later step can use it or close it again.
    private func releaseAccess() -> BluetoothCardAccess? {
        endConnection()
        canConnect = false
        boundCard = nil
        defer { access = nil }
        return access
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
