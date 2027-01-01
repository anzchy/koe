import Foundation
import KoeProtocol
@_spi(CardAccess) import KoeSession
import KoeTransport

/// Connects to one recording card, lists it and downloads confirmed recordings.
///
/// Creating this value does not touch Bluetooth. Only approved read commands and the
/// download command for a confirmed recording can be sent; there is no way to delete,
/// clear, set the clock of or update a card here. Key material stays in memory and is
/// dropped when the connection fails or ends.
///
/// The first transfer or repeated list under a download authorization takes over the
/// connection, so `sessions` then reports it as disconnected. Give the registration
/// policy `makeDownloadReview(_:)` instead: it checks the card again before every file
/// of the batch. Call `disconnect()` when the transfers have ended, and connect again
/// before choosing other recordings.
///
/// One value serves one card. The first verified serial number stays pinned, also after
/// `disconnect()`; to use another card, create a new `BluetoothCardAccess`.
public actor BluetoothCardAccess {
    /// Connection state, and the verified identity of the connected card.
    public nonisolated let sessions: SessionCoordinator
    /// The latest list and the recordings selected from it.
    public nonisolated let listing: RecordingListing
    private let radio: LimitedClosingRadio
    private let credentials: CardCredentials
    private let readFailures: CardReadFailureCollector
    private let adapter: BluetoothConnectionAdapter
    private var knownCards: [UUID: AdvertisedCard] = [:]
    private var selectedCard: ConnectedCard?
    private var discovering = false
    private var connecting = false
    private var connectIntent: UUID?
    private var cleanupCount = 0
    private var pendingTerminalCheck = false
    private var observing = false
    private var observation: Task<Void, Never>?

    // The card chosen by one successful `connect`. `id` is that connection's generation,
    // not the card's: connecting to the same card again is a different selection.
    private struct ConnectedCard {
        let id: UUID
        let card: AdvertisedCard
    }
    private struct Grant {
        let authorization: CardDownloadAuthorization
        let card: AdvertisedCard
        let keys: SessionKeyMaterial
        var verifiedViews: [UUID: SessionContext]
        var revokedForDownload = false
        // Definite identity/firmware facts must survive Listing's generic transport
        // error vocabulary. Catalog revocation alone still permits read-only lists.
        var identityChanged = false
    }
    private struct ConnectionAttempt: Equatable {
        let authorization: UUID
        let operation: UUID
        let generation: UUID
    }
    private var grant: Grant?
    private var operation: UUID?
    private var connectionAttempt: ConnectionAttempt?
    private var physical: (any BluetoothConnection)?
    private var opening: Task<CardDownloadLease, any Error>?
    private var logicalDrained = false
    // Internal test seams between the last session check and the decision below it.
    // They can only delay a real check; nil keeps the production path unchanged.
    private var connectionChecked: (@Sendable () async -> Void)?
    func setConnectionCheckedForTesting(_ action: @escaping @Sendable () async -> Void) { connectionChecked = action }
    private var authorizationChecked: (@Sendable () async -> Void)?
    func setAuthorizationCheckedForTesting(_ action: @escaping @Sendable () async -> Void) { authorizationChecked = action }

    /// `inventory` supplies existing local copies, so that selecting a recording can find them.
    public init(radio: any BluetoothRadio, inventory: any CandidateInventory = SuppliedCandidateInventory()) throws {
        try self.init(radio: radio, inventory: inventory, credentials: CardCredentials())
    }
    @_spi(CardAccess) public init(radio: any BluetoothRadio, inventory: any CandidateInventory = SuppliedCandidateInventory(),
                                  credentials: CardCredentials) throws {
        let radio = radio as? LimitedClosingRadio ?? LimitedClosingRadio(radio)
        let readFailures = CardReadFailureCollector()
        let adapter = BluetoothConnectionAdapter(radio: radio, credentials: credentials, readFailures: readFailures)
        let sessions = try SessionCoordinator(adapter: adapter)
        self.radio = radio; self.credentials = credentials; self.readFailures = readFailures
        self.adapter = adapter; self.sessions = sessions
        // A page includes a fresh 30s connection guard, 10s authentication guard
        // and a 3s full response window. This is a fault guard, NOT a longer scan.
        listing = RecordingListing(sessions: sessions, adapter: BluetoothListingAdapter(sessions: sessions, connections: adapter),
                                   inventory: inventory, configuration: ListingConfiguration(responseTimeout: .seconds(60)))
    }
    deinit { observation?.cancel() }

    // MARK: Connection

    /// Scans and returns the nearby cards.
    public func discover() async throws -> [AdvertisedCard] { try await discover(observer: nil) }
    @_spi(CardAccess) public func discover(observer: (any CardAccessObserver)?) async throws -> [AdvertisedCard] {
        guard grant == nil, !connecting, !discovering, cleanupCount == 0, !radio.isStuck else { throw ConnectionIssue.busy }
        readFailures.reset()
        discovering = true; defer { discovering = false }
        if (try? await sessions.currentSession()) != nil { throw ConnectionIssue.busy }
        knownCards.removeAll()
        await observer?.accepted()
        await adapter.use(observer)
        await observeSession()
        let cards = try await sessions.discover()
        knownCards = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        return cards
    }

    /// Connects to a discovered card and verifies its serial number. Both keys are
    /// 32 hexadecimal digits; they are neither stored nor logged.
    public func connect(_ id: UUID, device: String, transport: String) async throws -> SessionContext {
        try await connect(id, device: device, transport: transport, observer: nil)
    }
    @_spi(CardAccess) public func connect(_ id: UUID, device: String, transport: String,
                                          observer: (any CardAccessObserver)?) async throws -> SessionContext {
        guard !connecting, !discovering, cleanupCount == 0, grant == nil, !radio.isStuck else { throw ConnectionIssue.busy }
        readFailures.reset()
        let intent = UUID(); connectIntent = intent; connecting = true
        defer {
            if connectIntent == intent { connectIntent = nil }
            connecting = false
            if pendingTerminalCheck {
                pendingTerminalCheck = false
                Task { await self.clearEndedCredentials() }
            }
        }
        await observer?.accepted()
        await adapter.use(observer)
        do {
            await observeSession()
            try Task.checkCancellation()
            // A disconnect during the awaits above has already ended this attempt.
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            try await credentials.install(device: device, transport: transport)
            try Task.checkCancellation()
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            let connected = try await sessions.connect(to: id, keys: credentials.keys())
            await adapter.finishAuthentication(generation: connected.generation, succeeded: true)
            try Task.checkCancellation()
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            try await sessions.verify(connected)
            await connectionChecked?()
            // No suspension follows: a disconnect during the last check must not leave a selection.
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            selectedCard = knownCards[id].map { ConnectedCard(id: connected.generation, card: $0) }
            return connected
        } catch { selectedCard = nil; await credentials.clear(); throw error }
    }

    /// Reads the whole list. Check `isDownloadReady`: an incomplete read is returned, not thrown.
    public func refresh() async throws -> ListingReadResult {
        readFailures.reset()
        return try await listing.refresh()
    }

    /// Why the latest list read failed, if it did.
    public func readFailure() -> CardReadFailure? { readFailures.snapshot() }

    /// Ends every transfer, closes the connection and drops the keys and any download authorization.
    ///
    /// Returns within the limit of `LimitedClosingRadio`. What is dropped here is gone at once,
    /// also if Bluetooth has not let go by then. Until it has, everything that needs the card is
    /// refused as busy.
    public func disconnect() async {
        connectionAttempt = nil
        readFailures.reset()
        connectIntent = nil; cleanupCount += 1; defer { cleanupCount -= 1 }
        grant = nil; operation = nil; selectedCard = nil
        let opening = self.opening; self.opening = nil; opening?.cancel()
        let physical = self.physical; self.physical = nil
        await credentials.clear() // before the first wait for Bluetooth
        await physical?.close()
        if let late = try? await opening?.value { await late.connection.close() }
        await listing.invalidate(); await sessions.disconnect()
    }

    private func observeSession() async {
        guard !observing else { return }; observing = true
        let stream = await sessions.states()
        observation = Task { [weak self] in
            for await state in stream {
                if Task.isCancelled { break }
                switch state {
                case .failed, .disconnected: await self?.clearEndedCredentials()
                default: break
                }
            }
        }
    }
    private func clearEndedCredentials() async {
        if grant != nil { return } // an explicitly authorized download owns its keys
        if connecting { pendingTerminalCheck = true; return }
        guard cleanupCount == 0 else { return }
        cleanupCount += 1; defer { cleanupCount -= 1 }
        // A buffered failure from an old connection must not clear a new ready
        // session. No new installation can start while this check/clear awaits.
        switch await sessions.status() {
        case .failed, .disconnected: await credentials.clear()
        default: break
        }
    }

    // MARK: Download

    /// Returns a source limited to the authorized recordings. Nothing is sent until the
    /// queue begins a transfer. The authorization must be for the latest complete list.
    public func makeDownloadSource(_ authorization: CardDownloadAuthorization) async throws -> any DownloadSource {
        try await makeDownloadSource(authorization, observer: nil)
    }
    @_spi(CardAccess) public func makeDownloadSource(_ authorization: CardDownloadAuthorization,
                                                     observer: (any CardAccessObserver)?) async throws -> any DownloadSource {
        guard grant == nil, operation == nil, let card = selectedCard else { throw CardDownloadFailure.busy }
        try await sessions.verify(authorization.snapshot.session)
        guard await listing.currentResult()?.snapshot == authorization.snapshot else { throw CardDownloadFailure.incompleteList }
        let keys = try await credentials.keys()
        try Task.checkCancellation()
        try await sessions.verify(authorization.snapshot.session)
        await authorizationChecked?()
        guard grant == nil, operation == nil else { throw CardDownloadFailure.busy }
        // A disconnect clears the selection before its first suspension. Never let an
        // authorization that was being checked meanwhile outlive that disconnect, also
        // when the same card has been connected again: `id` names the connection.
        guard selectedCard?.id == card.id else { throw CardDownloadFailure.revoked }
        try Task.checkCancellation()
        connectionAttempt = nil
        grant = Grant(authorization: authorization, card: card.card, keys: keys,
                      verifiedViews: [authorization.snapshot.session.generation: authorization.snapshot.session])
        logicalDrained = false // the first acquisition closes the logical session
        return CardDownloadSource(authorization: authorization, connector: GrantConnector(access: self, observer: observer), observer: observer)
    }

    /// Returns what `DownloadRegistrationPolicy` needs as `sessions` and `lists` to check
    /// the card before every file of this batch. Call it after `makeDownloadSource(_:)`.
    public func makeDownloadReview(_ authorization: CardDownloadAuthorization) throws -> CardDownloadReview {
        try validate(authorization, session: authorization.snapshot.session)
        return CardDownloadReview(access: self, authorization: authorization)
    }

    /// Returns the card's hotspot for one Wi-Fi transfer under this authorization. Nothing is
    /// sent until its controller opens, so the list can still be checked before. From then on
    /// it holds the card's only connection: call `end()` before the list is read again.
    /// Call it after `makeDownloadSource(_:)`, once for every opening.
    public func makeHotspot(_ authorization: CardDownloadAuthorization, timing: HotspotTiming = HotspotTiming()) throws -> CardHotspotConnection {
        try validate(authorization, session: authorization.snapshot.session)
        return CardHotspotConnection(access: self, authorization: authorization, timing: timing)
    }
    // Refuses an ended authorization and a changed list before anything is connected.
    func acquireHotspot(_ authorization: CardDownloadAuthorization) async throws -> CardDownloadLease {
        try validate(authorization, session: authorization.snapshot.session)
        return try await acquire(authorization, attempt: nil, observer: nil)
    }

    /// Lists the card again. Under a download authorization every request uses a new,
    /// re-authenticated connection; a complete list that changed stops further downloads.
    public func snapshot() async throws -> ListSnapshot { try await snapshot(observer: nil) }
    @_spi(CardAccess) public func snapshot(observer: (any CardAccessObserver)?) async throws -> ListSnapshot {
        guard let authorization = grant?.authorization else { return try await listing.snapshot() }
        return try await relist(authorization, observer: observer, forReview: false)
    }
    // Reads the whole list on new, re-authenticated connections of this authorization
    // only. A complete list that differs from the authorized one ends its downloads. A
    // review also ends them at the first different count; a plain `snapshot` reads on,
    // because KoeProbe compares the complete new list to see what the card kept.
    fileprivate func relist(_ authorization: CardDownloadAuthorization, observer: (any CardAccessObserver)?,
                            forReview: Bool = true) async throws -> ListSnapshot {
        try validate(authorization)
        guard operation == nil, !radio.isStuck else { throw CardDownloadFailure.busy }
        let adapter = BluetoothListingAdapter { _, command, body, isComplete in
            try await self.read(authorization, command: command, body: body, until: isComplete, observer: observer)
        }
        let reader = RecordingListing(sessions: GrantSession(access: self, authorization: authorization),
                                      adapter: forReview ? ReviewListing(access: self, authorization: authorization, reader: adapter) : adapter,
                                      configuration: ListingConfiguration(responseTimeout: .seconds(60)))
        let result: ListSnapshot
        do { result = try await reader.snapshot() }
        catch {
            // RecordingListing deliberately compresses non-listing errors. Only
            // an explicitly latched identity fact may override transportFailure.
            if grant?.authorization.id == authorization.id, grant?.identityChanged == true { throw CardDownloadFailure.identityChanged }
            throw error
        }
        try validate(authorization)
        let original = Set(try authorization.snapshot.entries.map(CardRecordingKey.init))
        if Set(try result.entries.map(CardRecordingKey.init)) != original { grant?.revokedForDownload = true }
        else { grant?.verifiedViews[result.session.generation] = result.session }
        return result
    }

    // A definite list change. Late news about an earlier authorization changes nothing.
    fileprivate func endDownloads(_ authorization: CardDownloadAuthorization) {
        guard grant?.authorization.id == authorization.id else { return }
        grant?.revokedForDownload = true
    }

    // Ends a settled grant without another disconnect: its last transfer already
    // closed the only connection. A late call for an earlier grant changes nothing.
    @_spi(CardAccess) public func finishDownloads(for authorization: UUID) async {
        guard grant?.authorization.id == authorization else { return }
        cleanupCount += 1; defer { cleanupCount -= 1 }
        grant = nil
        await credentials.clear()
    }
    @_spi(CardAccess) public func connectionDiagnostic() async -> BluetoothConnectionDiagnostic? {
        guard let owned = connectionAttempt, grant?.authorization.id == owned.authorization else { return nil }
        let value = await radio.connectionDiagnostic(for: owned.generation)
        guard connectionAttempt == owned, grant?.authorization.id == owned.authorization else { return nil }
        return value
    }

    fileprivate func validate(_ authorization: CardDownloadAuthorization) throws {
        guard let grant, grant.authorization.id == authorization.id else { throw CardDownloadFailure.revoked }
        guard !grant.identityChanged else { throw CardDownloadFailure.identityChanged }
    }
    fileprivate func validate(_ authorization: CardDownloadAuthorization, session: SessionContext) throws {
        try validate(authorization)
        guard grant?.revokedForDownload == false, grant?.verifiedViews[session.generation] == session else { throw CardDownloadFailure.revoked }
    }
    @_spi(CardAccess) public func acquire(_ authorization: CardDownloadAuthorization, attempt: UUID?,
                                          observer: (any CardAccessObserver)?) async throws -> CardDownloadLease {
        try validate(authorization)
        guard operation == nil, !radio.isStuck, let grant else { throw CardDownloadFailure.busy }
        let owner = UUID(); operation = owner
        if !logicalDrained {
            logicalDrained = true
            await sessions.disconnect()
        }
        guard operation == owner, self.grant?.authorization.id == authorization.id else { throw CardDownloadFailure.revoked }
        // Bind synchronously before opening. Failure/cleanup never waits for a
        // diagnostic read; a paused UI can query this exact generation later.
        let generation = UUID(), radio = self.radio, card = grant.card, keys = grant.keys
        connectionAttempt = ConnectionAttempt(authorization: authorization.id, operation: owner, generation: generation)
        let work = Task {
            try await Self.open(radio: radio, card: card, keys: keys, expected: authorization.snapshot.session,
                                generation: generation, attempt: attempt, observer: observer)
        }
        opening = work
        do {
            let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            opening = nil
            guard operation == owner, self.grant?.authorization.id == authorization.id else { await value.connection.close(); throw CancellationError() }
            physical = value.connection
            return value
        } catch {
            if self.grant?.authorization.id == authorization.id, Self.isIdentityChange(error) {
                self.grant?.revokedForDownload = true
                self.grant?.identityChanged = true
            }
            if operation == owner { operation = nil; opening = nil }
            throw error
        }
    }
    @_spi(CardAccess) public func release(_ authorization: CardDownloadAuthorization, generation: UUID) {
        guard grant?.authorization.id == authorization.id, physical?.generation == generation else { return }
        physical = nil; operation = nil
    }
    private func read(_ authorization: CardDownloadAuthorization, command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?,
                      observer: (any CardAccessObserver)?) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        let lease = try await acquire(authorization, attempt: nil, observer: observer)
        do {
            let result = try await lease.connection.readOnlyWindow(command: command, body: body, until: isComplete)
            await lease.connection.close(); release(authorization, generation: lease.connection.generation)
            return result.replies
        } catch {
            await lease.connection.close(); release(authorization, generation: lease.connection.generation)
            throw error
        }
    }

    // Opens the already selected card: 30s to connect, 10s to authenticate as the
    // authorized serial number. Any failure closes the connection before returning.
    private static func open(radio: any BluetoothRadio, card: AdvertisedCard, keys: SessionKeyMaterial, expected: SessionContext,
                             generation: UUID, attempt: UUID?, observer: (any CardAccessObserver)?) async throws -> CardDownloadLease {
        if let observer {
            let point = await observer.now()
            // Acquiring a known selected peripheral does not scan or wait for a new
            // OS authorization dialog. These facts are not zero-duration samples.
            for stage in [CardAccessStage.discovery, .authorizationWait] {
                try await observer.record(stage, attempt: attempt, began: point, ended: point, succeeded: nil, occurred: false)
            }
        }
        switch try await cardDeadline(.seconds(30), operation: { await radio.availability() }) {
        case .available: break
        case .poweredOff: throw ConnectionIssue.bluetoothOff
        case .pending, .denied: throw ConnectionIssue.permissionDenied
        }
        let began = await observer?.now()
        let physical: any BluetoothConnection
        do {
            physical = try await cardDeadline(.seconds(30), discard: { await $0.close() }) { try await radio.connect(id: card.id, generation: generation) }
        } catch {
            if let observer, let began { try? await observer.record(.connection, attempt: attempt, began: began, ended: await observer.now(), succeeded: false, occurred: true) }
            throw error
        }
        do {
            if let observer, let began { try await observer.record(.connection, attempt: attempt, began: began, ended: await observer.now(), succeeded: true, occurred: true) }
            guard physical.generation == generation else { throw BluetoothFailure.staleGeneration }
            let authenticationBegan = await observer?.now()
            let identity: IdentityEvidence
            do {
                identity = try await cardDeadline(.seconds(10)) {
                    try await SessionAuthenticator.authenticate(card: card, link: PhysicalAuthenticationLink(connection: physical, staleError: BluetoothFailure.staleGeneration),
                                                                keys: keys, expectedIdentity: expected.identity)
                }
                if let observer, let authenticationBegan { try await observer.record(.authentication, attempt: attempt, began: authenticationBegan, ended: await observer.now(), succeeded: true, occurred: true) }
            } catch {
                if let observer, let authenticationBegan { try? await observer.record(.authentication, attempt: attempt, began: authenticationBegan, ended: await observer.now(), succeeded: false, occurred: true) }
                throw error
            }
            try Task.checkCancellation()
            return CardDownloadLease(connection: physical, session: SessionContext(generation: generation, identity: identity, firmware: expected.firmware))
        } catch { await physical.close(); throw error }
    }
    private static func isIdentityChange(_ error: any Error) -> Bool {
        if let issue = error as? ConnectionIssue {
            return [.identityChanged, .identityConflict, .firmwareConflict, .unverifiedFirmware].contains(issue)
        }
        return error as? CardDownloadFailure == .identityChanged
    }
}

/// Checks the card before each file of one authorized batch.
///
/// The session in which the user chose the recordings has ended by the second file. This
/// value answers for that session only while the authorization holds, and proves that the
/// list is unchanged only by reading all of it again from the same verified card. Another
/// card, firmware or list, and `disconnect()`, end it for good.
public struct CardDownloadReview: SessionProviding, ListProviding {
    private let access: BluetoothCardAccess
    private let authorization: CardDownloadAuthorization
    fileprivate init(access: BluetoothCardAccess, authorization: CardDownloadAuthorization) {
        self.access = access; self.authorization = authorization
    }
    /// The session of the authorized list. It says nothing about the list itself.
    public func currentSession() async throws -> SessionContext {
        try await verify(authorization.snapshot.session)
        return authorization.snapshot.session
    }
    public func verify(_ expected: SessionContext) async throws {
        guard expected == authorization.snapshot.session else { throw SessionFailure.staleSession }
        do { try await access.validate(authorization, session: expected) }
        catch CardDownloadFailure.identityChanged { throw SessionFailure.identityChanged }
        catch { throw SessionFailure.staleSession }
    }
    public func snapshot() async throws -> ListSnapshot { try await revalidate(authorization.snapshot) }
    /// Reads the whole list again. Returns what the card reported, under the authorized session.
    public func revalidate(_ expected: ListSnapshot) async throws -> ListSnapshot {
        guard expected == authorization.snapshot else { throw ListingFailure.selectionChanged }
        // An ended authorization is refused here: no connection, and no transport error to mistake it for.
        do { try await verify(authorization.snapshot.session) } catch { throw ListingFailure.sessionChanged }
        let fresh: ListSnapshot
        do { fresh = try await access.relist(authorization, observer: nil) }
        catch let failure as ListingFailure { throw failure }
        catch CardDownloadFailure.busy { throw ListingFailure.busy }
        catch is CardDownloadFailure { throw ListingFailure.sessionChanged }
        catch { throw ListingFailure.transportFailure }
        do { try await verify(authorization.snapshot.session) } catch { throw ListingFailure.selectionChanged }
        return ListSnapshot(session: authorization.snapshot.session, independentCount: fresh.independentCount,
                            entries: fresh.entries, coveredRanges: fresh.coveredRanges, completeness: fresh.completeness)
    }
    /// Local copies are matched when the user chooses, before the authorization.
    public func candidate(for entry: RecordingEntry) async throws -> CandidateMatch { throw ListingFailure.incomplete }
}

private struct GrantConnector: CardDownloadConnecting {
    let access: BluetoothCardAccess
    let observer: (any CardAccessObserver)?
    func validate(_ authorization: CardDownloadAuthorization, session: SessionContext) async throws { try await access.validate(authorization, session: session) }
    func acquire(_ authorization: CardDownloadAuthorization, attempt: UUID) async throws -> CardDownloadLease {
        try await access.acquire(authorization, attempt: attempt, observer: observer)
    }
    func release(_ authorization: CardDownloadAuthorization, generation: UUID) async { await access.release(authorization, generation: generation) }
}

// Every count comes from the verified card. One that differs from the authorized count
// proves a change, whatever happens to the rest of the read, so it is recorded at once.
// The reader also reports `countChanged` when the frames of one reply disagree, either in
// the count or only in the free space. Both end the authorization, even if the count is
// the authorized one: a card that is being written to is not proven unchanged.
private struct ReviewListing: ListingAdapter {
    let access: BluetoothCardAccess
    let authorization: CardDownloadAuthorization
    let reader: BluetoothListingAdapter
    func independentCount(_ request: ListingRequest) async throws -> ListingCountReply {
        do {
            let reply = try await reader.independentCount(request)
            guard reply.count == authorization.snapshot.independentCount else { throw ListingFailure.countChanged }
            return reply
        } catch ListingFailure.countChanged { // also two different counts or free-space values in one reply
            await access.endDownloads(authorization)
            throw ListingFailure.countChanged
        }
    }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply { try await reader.window(request) }
}

// Stands for the authorized card across the successive physical connections.
private struct GrantSession: SessionProviding {
    let access: BluetoothCardAccess
    let authorization: CardDownloadAuthorization
    let value: SessionContext
    init(access: BluetoothCardAccess, authorization: CardDownloadAuthorization) {
        self.access = access; self.authorization = authorization
        value = SessionContext(generation: UUID(), identity: authorization.snapshot.session.identity, firmware: authorization.snapshot.session.firmware)
    }
    func currentSession() async throws -> SessionContext { try await access.validate(authorization); return value }
    func verify(_ expected: SessionContext) async throws {
        try await access.validate(authorization)
        guard expected == value else { throw SessionFailure.staleSession }
    }
}
