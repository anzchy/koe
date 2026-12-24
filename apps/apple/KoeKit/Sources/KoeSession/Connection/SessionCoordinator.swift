import Foundation
import KoeProtocol
import KoeTransport

public actor SessionCoordinator: SessionProviding {
    private struct Active: Sendable {
        let id: UUID
        let token: SessionOperationToken
    }
    private let adapter: any ConnectionAdapter
    private let clock: any SessionTimeSource
    private let timing: ConnectionTiming
    private var state: ConnectionStatus = .idle
    private var active: Active?
    private var candidates: [AdvertisedCard] = []
    private var context: SessionContext?
    private var pinnedIdentity: IdentityEvidence?
    private var link: (any SessionLink)?
    private var linkGeneration: UUID?
    private var observation: Task<Void, Never>?
    private var attempted: Set<UUID> = []
    private var terminatedOperations: [UUID: ConnectionIssue] = [:]
    private var observers: [UUID: AsyncStream<ConnectionStatus>.Continuation] = [:]

    public init(adapter: any ConnectionAdapter, clock: any SessionTimeSource = ContinuousSessionTime(), timing: ConnectionTiming? = nil) throws {
        self.adapter = adapter; self.clock = clock; self.timing = try timing ?? ConnectionTiming()
    }
    deinit {
        active?.token.cancel()
        observation?.cancel()
        for observer in observers.values { observer.finish() }
        if let owned = link { Task { await owned.close() } }
    }
    public func status() -> ConnectionStatus { state }
    public func states() -> AsyncStream<ConnectionStatus> {
        let id = UUID()
        let pair = AsyncStream.makeStream(of: ConnectionStatus.self, bufferingPolicy: .bufferingNewest(32))
        observers[id] = pair.continuation
        pair.continuation.yield(state)
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return pair.stream
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func publish(_ value: ConnectionStatus) {
        state = value
        for observer in observers.values { observer.yield(value) }
    }
    private func begin() throws -> Active {
        guard active == nil else { throw ConnectionIssue.busy }
        let operation = Active(id: UUID(), token: SessionOperationToken())
        active = operation
        return operation
    }
    private func check(_ operation: Active) throws {
        guard active?.id == operation.id, !operation.token.isCancelled, !Task.isCancelled else { throw ConnectionIssue.cancelled }
    }
    private func permission(_ operation: Active) async throws {
        let adapter = adapter
        let availability = try await SessionDeadline.run(clock: clock, timeout: nil, issue: .permissionDenied, token: operation.token) {
            await adapter.availability()
        }
        try check(operation)
        let resolved: RadioAvailability
        if availability == .authorizationPending {
            publish(.waitingForPermission)
            resolved = try await SessionDeadline.run(clock: clock, timeout: nil, issue: .permissionDenied, token: operation.token) {
                try await adapter.waitForAuthorization()
            }
        } else { resolved = availability }
        try check(operation)
        switch resolved {
        case .available: return
        case .poweredOff: throw ConnectionIssue.bluetoothOff
        case .denied, .authorizationPending: throw ConnectionIssue.permissionDenied
        }
    }
    private func fail(_ error: any Error, operation: Active) async -> ConnectionIssue {
        let issue = terminatedOperations.removeValue(forKey: operation.id) ?? ((error is CancellationError) ? ConnectionIssue.cancelled : (error as? ConnectionIssue ?? .interrupted))
        if active?.id == operation.id {
            active = nil; context = nil; linkGeneration = nil
            observation?.cancel(); observation = nil
            let owned = link; link = nil
            publish(.failed(issue))
            if let owned { await owned.close() }
        }
        return issue
    }

    public func discover() async throws -> [AdvertisedCard] {
        // Existing consumers keep their lease until an explicit disconnect.
        guard context == nil else { throw ConnectionIssue.busy }
        let operation = try begin()
        context = nil; candidates.removeAll()
        observation?.cancel(); observation = nil; linkGeneration = nil
        link = nil
        do {
            try await permission(operation)
            for attempt in 1...2 {
                try check(operation)
                publish(.scanning(attempt: attempt))
                let tag = UUID(), adapter = adapter, duration = timing.scan
                let window = SessionScanWindow(generation: tag)
                defer { window.seal() }
                let result: [AdvertisedCard]
                do {
                    result = try await SessionDeadline.run(clock: clock, timeout: duration, issue: .scanTimeout,
                        token: operation.token, expiration: { try window.finish() }) {
                        try await adapter.scan(window: duration, generation: tag, report: { window.receive($0) })
                        return try window.finish()
                    }
                } catch ConnectionIssue.scanTimeout {
                    try check(operation)
                    if attempt == 1 { continue }
                    throw ConnectionIssue.scanTimeout
                }
                try check(operation)
                // Identify candidate ids first, then retain ALL observations of
                // each id, including evidence delivered before its name/company.
                let candidateIDs = Set(result.filter {
                    ($0.name ?? "").hasPrefix("Get-") || $0.companyID == 0x544a
                }.map(\.id))
                var unique: [UUID: AdvertisedCard] = [:]
                var order: [UUID] = []
                for candidate in result where candidateIDs.contains(candidate.id) {
                    if let old = unique[candidate.id] {
                        unique[candidate.id] = try supplement(old, with: candidate)
                    } else {
                        order.append(candidate.id)
                        unique[candidate.id] = candidate
                    }
                }
                if !unique.isEmpty {
                    candidates = order.compactMap { unique[$0] }
                    active = nil; publish(.selectionRequired(count: candidates.count))
                    return candidates
                }
            }
            throw ConnectionIssue.noDevice
        } catch { throw await fail(error, operation: operation) }
    }

    private func supplement(_ previous: AdvertisedCard, with incoming: AdvertisedCard) throws -> AdvertisedCard {
        guard previous.id == incoming.id else { throw ConnectionIssue.identityConflict }
        func field<Value: Equatable>(_ known: Value?, _ observed: Value?) throws -> Value? {
            if let known, let observed, known != observed { throw ConnectionIssue.identityConflict }
            return known ?? observed
        }
        // Manufacturer data is opaque evidence here: supplement a missing
        // payload, but never splice or reinterpret conflicting identity/version
        // bytes. Firmware/layout verification remains a separate connect gate.
        return try AdvertisedCard(id: previous.id,
            name: field(previous.name, incoming.name),
            companyID: field(previous.companyID, incoming.companyID),
            manufacturerData: field(previous.manufacturerData, incoming.manufacturerData))
    }

    public func connect(to selection: UUID? = nil, keys: SessionKeyMaterial?, expectedIdentity: IdentityEvidence? = nil) async throws -> SessionContext {
        guard active == nil else { throw ConnectionIssue.busy }
        guard context == nil else { throw ConnectionIssue.busy }
        let candidate: AdvertisedCard
        if let selection {
            guard let selected = candidates.first(where: { $0.id == selection }) else { throw ConnectionIssue.invalidSelection }
            candidate = selected
        } else {
            guard candidates.count == 1, let only = candidates.first else {
                throw candidates.isEmpty ? ConnectionIssue.invalidSelection : ConnectionIssue.ambiguousCandidates
            }
            candidate = only
        }
        let operation = try begin()
        do {
            let firmware = try DeviceEvidenceValidator.advertisement(candidate, adapterKind: adapter.kind)
            if firmware == .authenticated025 && keys == nil { throw ConnectionIssue.missingCredential }
            try await permission(operation)
            var connected: (any SessionLink)?
            for attempt in 1...3 {
                try check(operation)
                publish(.connecting(attempt: attempt))
                let tag = UUID(), adapter = adapter
                do {
                    let value = try await SessionDeadline.run(clock: clock, timeout: timing.connect,
                        issue: .connectionTimeout, token: operation.token,
                        discard: { obsolete in await obsolete.close() }) {
                            try await adapter.connect(to: candidate, generation: tag)
                        }
                    do { try check(operation) }
                    catch { await value.close(); throw error }
                    guard value.generation == tag else { await value.close(); throw ConnectionIssue.staleReply }
                    connected = value
                    link = value; linkGeneration = tag
                    watch(value, generation: tag)
                    break
                } catch {
                    try check(operation)
                    let issue = error as? ConnectionIssue ?? .connectionFailed
                    guard [.connectionFailed, .connectionTimeout, .interrupted].contains(issue) else { throw issue }
                    if attempt == 3 { throw issue }
                }
            }
            guard let connected else { throw ConnectionIssue.connectionFailed }
            try check(operation)
            publish(.authenticating)
            let expected = expectedIdentity ?? pinnedIdentity
            if let pinnedIdentity, let expectedIdentity, pinnedIdentity != expectedIdentity { throw ConnectionIssue.identityChanged }
            let identity: IdentityEvidence
            let informationVersion: String
            if firmware == .authenticated025 {
                guard let keys else { throw ConnectionIssue.missingCredential }
                identity = try await SessionDeadline.run(clock: clock, timeout: timing.authentication,
                    issue: .authenticationTimeout, token: operation.token) {
                        try await SessionAuthenticator.authenticate(card: candidate, link: connected, keys: keys, expectedIdentity: expected)
                    }
                informationVersion = firmware.rawValue
            } else {
                let evidence = try await SessionDeadline.run(clock: clock, timeout: timing.authentication,
                    issue: .authenticationTimeout, token: operation.token) { try await connected.legacyEvidence() }
                guard evidence.generation == connected.generation else { throw ConnectionIssue.staleReply }
                if let information = evidence.deviceInformation { try DeviceEvidenceValidator.information(information, matches: candidate) }
                if let serial = evidence.serialReply { _ = try DeviceEvidenceValidator.serial(serial) }
                guard adapter.kind == .synthetic, let payload = candidate.manufacturerData, payload.count >= 6,
                      let name = candidate.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ConnectionIssue.weakIdentityNotPermitted }
                identity = .weakAdvertisement(manufacturerPrefix: Data(payload.prefix(6)), name: name)
                if let expected, expected != identity { throw ConnectionIssue.identityChanged }
                informationVersion = evidence.deviceInformation == nil ? "unavailable-synthetic" : firmware.rawValue
            }
            try check(operation)
            guard linkGeneration == connected.generation else { throw ConnectionIssue.cancelled }
            let ready = SessionContext(generation: connected.generation, identity: identity,
                firmware: FirmwareEvidence(advertisementVersion: firmware.rawValue, deviceInformationVersion: informationVersion))
            pinnedIdentity = identity; context = ready; active = nil; publish(.ready)
            return ready
        } catch { throw await fail(error, operation: operation) }
    }

    private func watch(_ connection: any SessionLink, generation: UUID) {
        observation?.cancel()
        observation = Task { [weak self] in
            let stream = await connection.notices()
            for await notice in stream {
                if Task.isCancelled { break }
                await self?.receive(notice, observerGeneration: generation)
            }
        }
    }
    private func receive(_ notice: ConnectionNotice, observerGeneration: UUID) async {
        guard notice.generation == observerGeneration, linkGeneration == observerGeneration else { return }
        let issue: ConnectionIssue
        switch notice.kind {
        case .disconnected: issue = .interrupted
        case .permissionLost: issue = .permissionDenied
        case .bluetoothOff: issue = .bluetoothOff
        }
        if let active { terminatedOperations[active.id] = issue; active.token.cancel() }
        active = nil; context = nil; linkGeneration = nil
        let owned = link; link = nil
        observation?.cancel(); observation = nil
        publish(.failed(issue))
        if let owned { await owned.close() }
    }
    public func disconnect() async {
        if let active { terminatedOperations[active.id] = .cancelled; active.token.cancel() }
        active = nil; context = nil; candidates.removeAll(); linkGeneration = nil
        let owned = link; link = nil
        observation?.cancel(); observation = nil
        publish(.disconnected)
        if let owned { await owned.close() }
    }
    private func readyContext() throws -> SessionContext {
        guard let context, state == .ready else { throw SessionFailure.unavailable }
        return context
    }
    public func currentSession() async throws -> SessionContext { try readyContext() }
    private func checkContext(_ expected: SessionContext) throws {
        let current = try readyContext()
        guard current.identity == expected.identity else { throw SessionFailure.identityChanged }
        guard current.generation == expected.generation, current.firmware == expected.firmware else { throw SessionFailure.staleSession }
    }
    public func verify(_ expected: SessionContext) async throws { try checkContext(expected) }
    public func verifiedSession() async throws -> SessionContext {
        let ready = try readyContext()
        guard case .verifiedSerial = ready.identity else { throw ConnectionIssue.weakIdentityNotPermitted }
        return ready
    }

    public func sendReadOnly(id: UUID, command: UInt16, body: Data = Data(), session: SessionContext) async throws -> SendOutcome {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        try checkContext(session)
        guard active == nil else { throw ConnectionIssue.busy }
        guard !attempted.contains(id) else { throw ConnectionIssue.alreadyAttempted }
        guard let connection = link else { throw ConnectionIssue.notReady }
        let bytes = try Frame(command: command, body: body).encoded()
        let operation = try begin()
        attempted.insert(id)
        var outcome: SendOutcome
        do {
            outcome = try await SessionDeadline.run(clock: clock, timeout: timing.authentication, issue: .sendUnknown, token: operation.token) {
                try await connection.writeControl(bytes, request: id)
            }
        } catch { outcome = .unknown }
        terminatedOperations.removeValue(forKey: operation.id)
        if active?.id != operation.id || context?.generation != session.generation { outcome = .unknown }
        if outcome == .unknown {
            if active?.id == operation.id { _ = await fail(ConnectionIssue.sendUnknown, operation: operation) }
        } else {
            if outcome == .notSent { attempted.remove(id) }
            if active?.id == operation.id { active = nil }
        }
        return outcome
    }
}
