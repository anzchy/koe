import Foundation
import KoeProtocol
import KoeTransport

// Maps one radio to the coordinator's connection seam. Each logical session keeps
// the observer that was current when its connection began.
@_spi(CardAccess) public actor BluetoothConnectionAdapter: ConnectionAdapter {
    public nonisolated let kind = ConnectionAdapterKind.device
    private let radio: any BluetoothRadio
    private let credentials: CardCredentials
    private let readFailures: CardReadFailureCollector
    private var observer: (any CardAccessObserver)?
    public func use(_ observer: (any CardAccessObserver)?) { self.observer = observer }
    private var links: [UUID: BluetoothSessionLink] = [:]
    public init(radio: any BluetoothRadio, credentials: CardCredentials, readFailures: CardReadFailureCollector = CardReadFailureCollector()) {
        self.radio = radio; self.credentials = credentials; self.readFailures = readFailures
    }
    public func availability() async -> RadioAvailability {
        let observer = self.observer, value = await radio.availability()
        if value != .pending, let observer {
            let point = await observer.now()
            try? await observer.record(.authorizationWait, attempt: nil, began: point, ended: point, succeeded: nil, occurred: false)
        }
        return map(value)
    }
    public func waitForAuthorization() async throws -> RadioAvailability {
        let observer = self.observer, began = await observer?.now()
        do {
            let value = try await radio.waitForAuthorization()
            if let observer, let began { await observer.finished(.authorizationWait, since: began, succeeded: value == .available) }
            return map(value)
        } catch {
            if let observer, let began { await observer.finished(.authorizationWait, since: began, succeeded: false) }
            throw error
        }
    }
    public func finishAuthentication(generation: UUID, succeeded: Bool) async { await links[generation]?.finishAuthenticationTiming(succeeded: succeeded) }
    private func map(_ value: BluetoothAvailability) -> RadioAvailability {
        switch value { case .available: .available; case .pending: .authorizationPending; case .denied: .denied; case .poweredOff: .poweredOff }
    }
    public func scan(window: Duration, generation: UUID, report: @escaping @Sendable (ConnectionScanEvent) -> Void) async throws {
        let observer = self.observer, began = await observer?.now()
        do {
            try await radio.scan(generation: generation) { event in
                switch event {
                case .started(let epoch): report(.started(generation: epoch))
                case .discovered(let epoch, let card):
                    report(.discovered(generation: epoch, card: AdvertisedCard(id: card.id, name: card.name, companyID: card.companyID, manufacturerData: card.manufacturerData)))
                }
            }
            if let observer, let began { await observer.finished(.discovery, since: began, succeeded: true) }
        } catch {
            if let observer, let began { await observer.finished(.discovery, since: began, succeeded: error is CancellationError ? nil : false) }
            if error is CancellationError { throw CancellationError() }
            if let value = error as? BluetoothFailure, value == .denied { throw ConnectionIssue.permissionDenied }
            if let value = error as? BluetoothFailure, value == .poweredOff { throw ConnectionIssue.bluetoothOff }
            throw ConnectionIssue.interrupted
        }
    }
    public func connect(to card: AdvertisedCard, generation: UUID) async throws -> any SessionLink {
        let observer = self.observer, began = await observer?.now()
        do {
            let epoch = UUID()
            let native = try await radio.connect(id: card.id, generation: epoch)
            guard native.generation == epoch else { await native.close(); throw ConnectionIssue.staleReply }
            if let observer, let began { await observer.finished(.connection, since: began, succeeded: true) }
            let link = BluetoothSessionLink(generation: generation, physical: native, card: card, radio: radio, credentials: credentials, observer: observer, readFailures: readFailures)
            links[generation] = link
            await link.observe()
            return link
        } catch {
            if let observer, let began { await observer.finished(.connection, since: began, succeeded: false) }
            if error is CancellationError { throw CancellationError() }
            if let issue = error as? ConnectionIssue { throw issue }
            if let issue = error as? BluetoothFailure {
                if issue == .denied { throw ConnectionIssue.permissionDenied }
                if issue == .poweredOff { throw ConnectionIssue.bluetoothOff }
                if issue == .staleGeneration { throw ConnectionIssue.staleReply }
            }
            throw ConnectionIssue.connectionFailed
        }
    }
    public func link(for session: SessionContext) throws -> BluetoothSessionLink {
        guard let link = links[session.generation] else { throw ConnectionIssue.notReady }; return link
    }
}

// A logical coordinator lease owns successive physical epochs. Only this actor
// may rotate them; each control request uses a fresh physical link and normal
// authentication against the lease's verified SN. No native packet is relabelled
// without checking its physical epoch. Old observers are detached BEFORE close.
@_spi(CardAccess) public actor BluetoothSessionLink: SessionLink {
    public nonisolated let generation: UUID
    private let card: AdvertisedCard
    private let radio: any BluetoothRadio
    private let credentials: CardCredentials
    private let observer: (any CardAccessObserver)?
    private let readFailures: CardReadFailureCollector
    private var readDiagnosticOperation: UUID?
    private var readDiagnosticPhase: CardReadFailure.Phase = .closeOld
    private var authBegan: Duration?
    private var authFinished = false
    private var physical: (any BluetoothConnection)?
    private var watcher: Task<Void, Never>?
    private var closed = false
    private var reading = false
    private let events = AsyncStream<ConnectionNotice>.makeStream(bufferingPolicy: .bufferingNewest(8))
    init(generation: UUID, physical: any BluetoothConnection, card: AdvertisedCard, radio: any BluetoothRadio, credentials: CardCredentials, observer: (any CardAccessObserver)?, readFailures: CardReadFailureCollector) {
        self.generation = generation; self.physical = physical; self.card = card; self.radio = radio; self.credentials = credentials
        self.observer = observer; self.readFailures = readFailures
    }
    public func observe() {
        guard let physical else { return }
        let epoch = physical.generation
        watcher = Task { [weak self] in
            for await notice in await physical.notices() {
                if Task.isCancelled { break }
                await self?.notice(notice, epoch: epoch)
            }
        }
    }
    private func notice(_ notice: BluetoothNotice, epoch: UUID) {
        guard !closed, physical?.generation == epoch else { return }
        if let operation = readDiagnosticOperation {
            readFailures.noticed(operation, phase: readDiagnosticPhase, kind: notice)
        }
        let kind: ConnectionNotice.Kind
        switch notice { case .disconnected: kind = .disconnected; case .permissionLost: kind = .permissionLost; case .poweredOff: kind = .bluetoothOff }
        events.continuation.yield(ConnectionNotice(generation: generation, kind: kind))
    }
    public func writeAuthentication(_ encryptedBlock: Data, request: UUID) async throws -> SendOutcome {
        guard !closed, !reading, let physical else { throw ConnectionIssue.notReady }
        if !authFinished, authBegan == nil { authBegan = await observer?.now() }
        return try await physical.writeAuthentication(encryptedBlock)
    }
    func finishAuthenticationTiming(succeeded: Bool) async {
        guard !authFinished else { return }; authFinished = true
        if let observer, let authBegan { await observer.finished(.authentication, since: authBegan, succeeded: succeeded) }
        authBegan = nil
    }
    public func readAuthentication() async throws -> GenerationPacket {
        try Task.checkCancellation()
        guard !closed, !reading, let physical else { throw ConnectionIssue.notReady }
        let packet = try await physical.readAuthentication()
        guard !closed, self.physical?.generation == physical.generation, packet.generation == physical.generation else { throw ConnectionIssue.staleReply }
        return GenerationPacket(generation: generation, bytes: packet.bytes)
    }
    public func writeControl(_ encodedFrame: Data, request: UUID) throws -> SendOutcome {
        // Unwindowed writes are not exposed. Listing uses the narrow
        // readOnlyWindow boundary below; no download capability exists here.
        throw TransportFailure.forbiddenCommand
    }
    public func notices() -> AsyncStream<ConnectionNotice> { events.stream }
    public func close() async {
        guard !closed else { return }
        closed = true; watcher?.cancel(); watcher = nil
        await finishAuthenticationTiming(succeeded: false)
        let owned = physical; physical = nil
        events.continuation.finish()
        await owned?.close()
    }
    public func read(session: SessionContext, command: UInt16, body: Data, until isComplete: BluetoothWindowCheck? = nil) async throws -> [Data] {
        try Task.checkCancellation()
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard session.generation == generation, !closed, !reading else { throw ConnectionIssue.notReady }
        let diagnosticOperation = readFailures.begin()
        readDiagnosticOperation = diagnosticOperation; readDiagnosticPhase = .closeOld
        reading = true
        defer { reading = false; readDiagnosticOperation = nil }
        watcher?.cancel(); watcher = nil
        let old = physical; physical = nil
        await old?.close() // real disconnect barrier; native slot stays sealed on timeout
        do {
            try Task.checkCancellation()
            readDiagnosticPhase = .reconnect
            let radio = self.radio, id = card.id, epoch = UUID()
            let connectionBegan = await observer?.now()
            let next: any BluetoothConnection
            do {
                next = try await cardDeadline(.seconds(30), discard: { await $0.close() }) { try await radio.connect(id: id, generation: epoch) }
                if let observer, let connectionBegan { await observer.finished(.connection, since: connectionBegan, succeeded: true) }
            } catch {
                if let observer, let connectionBegan { await observer.finished(.connection, since: connectionBegan, succeeded: false) }
                throw error
            }
            guard next.generation == epoch else { await next.close(); throw ConnectionIssue.staleReply }
            guard !closed else { await next.close(); throw ConnectionIssue.cancelled }
            physical = next
            readDiagnosticPhase = .reauthenticate
            let keys = try await credentials.keys(), card = self.card
            let facade = PhysicalAuthenticationLink(connection: next, staleError: ConnectionIssue.staleReply)
            let authenticationBegan = await observer?.now()
            do {
                _ = try await cardDeadline(.seconds(10)) { try await SessionAuthenticator.authenticate(card: card, link: facade, keys: keys, expectedIdentity: session.identity) }
                if let observer, let authenticationBegan { await observer.finished(.authentication, since: authenticationBegan, succeeded: true) }
            } catch {
                if let observer, let authenticationBegan { await observer.finished(.authentication, since: authenticationBegan, succeeded: false) }
                throw error
            }
            try Task.checkCancellation()
            guard !closed, physical?.generation == next.generation else { throw ConnectionIssue.staleReply }
            readDiagnosticPhase = command == 0x42 ? .readCountWindow : command == 0x43 ? .readListWindow : .readStatusWindow
            observe()
            let result = try await next.readOnlyWindow(command: command, body: body, until: isComplete)
            try Task.checkCancellation()
            guard !closed, physical?.generation == next.generation else { throw ConnectionIssue.staleReply }
            if result.endedEarly {
                // The card may still be sending. Detach the observer first: this planned
                // disconnect must not end the logical session.
                watcher?.cancel(); watcher = nil; physical = nil
                await next.close()
                guard !closed else { throw ConnectionIssue.staleReply }
            }
            readFailures.succeeded(diagnosticOperation)
            return result.replies
        } catch {
            // Capture before the coordinator compresses this into interrupted.
            // A physical-notice fallback outranks cancellation from UI cleanup.
            readFailures.failed(diagnosticOperation, phase: readDiagnosticPhase, error: error)
            events.continuation.yield(ConnectionNotice(generation: generation, kind: .disconnected))
            await close()
            throw error
        }
    }
}

// Authenticates exactly one physical epoch; a packet from another epoch is an
// error, never relabelled. Callers keep their own failure vocabulary.
@_spi(CardAccess) public struct PhysicalAuthenticationLink: SessionLink {
    private let connection: any BluetoothConnection
    private let staleError: any Error
    public init(connection: any BluetoothConnection, staleError: any Error) { self.connection = connection; self.staleError = staleError }
    public var generation: UUID { connection.generation }
    public func writeAuthentication(_ encryptedBlock: Data, request: UUID) async throws -> SendOutcome { try await connection.writeAuthentication(encryptedBlock) }
    public func readAuthentication() async throws -> GenerationPacket {
        let packet = try await connection.readAuthentication()
        guard packet.generation == generation else { throw staleError }
        return GenerationPacket(generation: generation, bytes: packet.bytes)
    }
    public func writeControl(_ encodedFrame: Data, request: UUID) throws -> SendOutcome { throw TransportFailure.forbiddenCommand }
    public func notices() -> AsyncStream<ConnectionNotice> { AsyncStream { $0.finish() } }
    public func close() async { await connection.close() }
}
