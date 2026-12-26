import Foundation
import KoeProtocol
import KoeTransport
import KoeSession

// Only typed, fixed vocabulary crosses the presentation boundary. No error or
// transport payload is retained by the diagnostic snapshot.
public struct ProbeReadFailureDiagnostic: Equatable, Sendable {
    public enum Phase: String, Sendable {
        case closeOld = "close_old", reconnect, reauthenticate = "reauth"
        case readCountWindow = "read_count_window", readListWindow = "read_list_window", readStatusWindow = "read_status_window"
    }
    public enum Code: String, Sendable {
        case cancelled, timeout, unavailable, denied, poweredOff = "powered_off", disconnected, busy
        case staleGeneration = "stale_generation", invalidGATT = "invalid_gatt", invalidAuthentication = "invalid_authentication"
        case unexpectedResponse = "unexpected_response", incompleteWindow = "incomplete_window", responseLimit = "response_limit", unconfirmedWrite = "unconfirmed_write"
        case authenticationRejected = "authentication_rejected", authenticationNotSent = "authentication_not_sent"
        case missingCredential = "missing_credential", invalidCredential = "invalid_credential", staleReply = "stale_reply"
        case malformedFrame = "malformed_frame", oversizedBody = "oversized_body", badCRC = "bad_crc", truncated
        case invalidList = "invalid_list", unknownCount = "unknown_count", incompleteList = "incomplete_list"
        case identityChanged = "identity_changed", invalidEvidence = "invalid_evidence", forbiddenCommand = "forbidden_command", invalidRequest = "invalid_request", other
    }
    public let phase: Phase
    public let errorCode: Code
    public let elapsedMilliseconds: Int
    public var statusText: String { "read_failure stage=\(phase.rawValue) error=\(errorCode.rawValue) elapsed_ms=\(elapsedMilliseconds)" }
}

// One bounded in-memory slot. A token prevents a late old window from
// publishing over an explicit reset or a newer successful window.
final class ProbeReadFailureCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var operation: UUID?
    private var began = ContinuousClock.now
    private var value: ProbeReadFailureDiagnostic?
    private var priority = -1
    func begin() -> UUID {
        lock.withLock {
            let token = UUID(); operation = token; began = .now; value = nil; priority = -1
            return token
        }
    }
    func reset() { lock.withLock { operation = nil; value = nil; priority = -1 } }
    func succeeded(_ token: UUID) {
        lock.withLock {
            guard operation == token else { return }
            // Seal the completed token but retain any terminal notice already
            // observed. Coordinator delivery may lag a successful window return.
            // Only an explicit reset or a new read may retire that evidence.
            operation = nil
            if value == nil { priority = -1 }
        }
    }
    func failed(_ token: UUID, phase: ProbeReadFailureDiagnostic.Phase, error: any Error) {
        let code = Self.code(error)
        record(token, phase: phase, code: code, priority: code == .cancelled ? 0 : 2)
    }
    func noticed(_ token: UUID, phase: ProbeReadFailureDiagnostic.Phase, kind: BluetoothNotice) {
        let code: ProbeReadFailureDiagnostic.Code
        switch kind { case .disconnected: code = .disconnected; case .permissionLost: code = .denied; case .poweredOff: code = .poweredOff }
        record(token, phase: phase, code: code, priority: 1)
    }
    private func record(_ token: UUID, phase: ProbeReadFailureDiagnostic.Phase, code: ProbeReadFailureDiagnostic.Code, priority: Int) {
        lock.withLock {
            guard operation == token, priority > self.priority else { return }
            let elapsed = began.duration(to: .now).components
            let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            value = ProbeReadFailureDiagnostic(phase: phase, errorCode: code,
                elapsedMilliseconds: Int(min(86_400_000, max(0, milliseconds))))
            self.priority = priority
        }
    }
    func snapshot() -> ProbeReadFailureDiagnostic? { lock.withLock { value } }
    private static func code(_ error: any Error) -> ProbeReadFailureDiagnostic.Code {
        if error is CancellationError { return .cancelled }
        if let failure = error as? BluetoothFailure {
            switch failure {
            case .unavailable: return .unavailable
            case .denied: return .denied
            case .poweredOff: return .poweredOff
            case .disconnected: return .disconnected
            case .busy: return .busy
            case .staleGeneration: return .staleGeneration
            case .invalidGATT: return .invalidGATT
            case .invalidAuthentication: return .invalidAuthentication
            case .unexpectedResponse: return .unexpectedResponse
            case .incompleteWindow: return .incompleteWindow
            case .responseLimit: return .responseLimit
            case .unconfirmedWrite: return .unconfirmedWrite
            }
        }
        if let failure = error as? ConnectionIssue {
            switch failure {
            case .cancelled: return .cancelled
            case .connectionTimeout, .authenticationTimeout, .scanTimeout: return .timeout
            case .permissionDenied: return .denied
            case .bluetoothOff: return .poweredOff
            case .busy: return .busy
            case .staleReply: return .staleReply
            case .identityChanged: return .identityChanged
            case .authenticationRejected: return .authenticationRejected
            case .authenticationNotSent: return .authenticationNotSent
            case .sendUnknown: return .unconfirmedWrite
            case .missingCredential: return .missingCredential
            case .invalidCredential: return .invalidCredential
            case .invalidReply, .unverifiedFirmware, .firmwareConflict, .identityConflict, .missingSerial, .invalidSerial, .weakIdentityNotPermitted: return .invalidEvidence
            default: return .other
            }
        }
        if let failure = error as? ProtocolFailure {
            switch failure {
            case .malformedFrame: return .malformedFrame
            case .oversizedBody: return .oversizedBody
            case .badCRC: return .badCRC
            case .truncated: return .truncated
            case .invalidList: return .invalidList
            case .unknownCount: return .unknownCount
            case .incompleteList: return .incompleteList
            case .timeout: return .timeout
            }
        }
        if let failure = error as? TransportFailure {
            switch failure { case .forbiddenCommand: return .forbiddenCommand; case .invalidRequest: return .invalidRequest; case .busy: return .busy; default: return .unconfirmedWrite }
        }
        return .other
    }
}

public actor ProbeCredentials {
    private var material: SessionKeyMaterial?
    public init() {}
    public func install(device: String, transport: String) throws {
        func bytes(_ text: String) throws -> Data {
            guard text.utf8.count == 32, text.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { throw ConnectionIssue.invalidCredential }
            var result = Data(); var index = text.startIndex
            for _ in 0..<16 { let end = text.index(index, offsetBy: 2); guard let byte = UInt8(text[index..<end], radix: 16) else { throw ConnectionIssue.invalidCredential }; result.append(byte); index = end }
            return result
        }
        material = nil
        material = try SessionKeyMaterial(device: bytes(device), transport: bytes(transport))
    }
    public func keys() throws -> SessionKeyMaterial { guard let material else { throw ConnectionIssue.missingCredential }; return material }
    public func clear() { material = nil }
}

public actor ProbeConnectionAdapter: ConnectionAdapter {
    public nonisolated let kind = ConnectionAdapterKind.device
    private let radio: any BluetoothRadio
    private let credentials: ProbeCredentials
    private let timings: ProbeTimingRecorder?
    private let readFailures: ProbeReadFailureCollector
    private var preparationScope: ProbeTimingScope = .batch
    func usePreparationScope(_ id: UUID) { preparationScope = .attempt(id) }
    private var links: [UUID: ProbeLink] = [:]
    public init(radio: any BluetoothRadio, credentials: ProbeCredentials, timings: ProbeTimingRecorder? = nil) {
        self.radio = radio; self.credentials = credentials; self.timings = timings; self.readFailures = ProbeReadFailureCollector()
    }
    init(radio: any BluetoothRadio, credentials: ProbeCredentials, timings: ProbeTimingRecorder?, readFailures: ProbeReadFailureCollector) {
        self.radio = radio; self.credentials = credentials; self.timings = timings; self.readFailures = readFailures
    }
    public func availability() async -> RadioAvailability {
        let scope = preparationScope, value = await radio.availability()
        if value != .pending, let timings {
            let point = await timings.now()
            try? await timings.record(.init(scope: scope, phase: .authorizationWait, began: point, ended: point, observation: .notOccurred))
        }
        return map(value)
    }
    public func waitForAuthorization() async throws -> RadioAvailability {
        let scope = preparationScope, began = await timings?.now()
        do {
            let value = try await radio.waitForAuthorization()
            if let timings, let began { try? await timings.record(.init(scope: scope, phase: .authorizationWait, began: began, ended: await timings.now(), succeeded: value == .available)) }
            return map(value)
        } catch {
            if let timings, let began { try? await timings.record(.init(scope: scope, phase: .authorizationWait, began: began, ended: await timings.now(), succeeded: false)) }
            throw error
        }
    }
    func finishAuthentication(generation: UUID, succeeded: Bool) async { await links[generation]?.finishAuthenticationTiming(succeeded: succeeded) }
    private func map(_ value: BluetoothAvailability) -> RadioAvailability {
        switch value { case .available: .available; case .pending: .authorizationPending; case .denied: .denied; case .poweredOff: .poweredOff }
    }
    public func scan(window: Duration, generation: UUID, report: @escaping @Sendable (ConnectionScanEvent) -> Void) async throws {
        let scope = preparationScope, began = await timings?.now()
        do {
            try await radio.scan(generation: generation) { event in
                switch event {
                case .started(let epoch): report(.started(generation: epoch))
                case .discovered(let epoch, let card):
                    report(.discovered(generation: epoch, card: AdvertisedCard(id: card.id, name: card.name, companyID: card.companyID, manufacturerData: card.manufacturerData)))
                }
            }
            if let timings, let began { try? await timings.record(.init(scope: scope, phase: .discovery, began: began, ended: await timings.now(), succeeded: true)) }
        } catch {
            if let timings, let began { try? await timings.record(.init(scope: scope, phase: .discovery, began: began, ended: await timings.now(), succeeded: error is CancellationError ? nil : false)) }
            if error is CancellationError { throw CancellationError() }
            if let value = error as? BluetoothFailure, value == .denied { throw ConnectionIssue.permissionDenied }
            if let value = error as? BluetoothFailure, value == .poweredOff { throw ConnectionIssue.bluetoothOff }
            throw ConnectionIssue.interrupted
        }
    }
    public func connect(to card: AdvertisedCard, generation: UUID) async throws -> any SessionLink {
        let scope = preparationScope, began = await timings?.now()
        do {
            let epoch = UUID()
            let native = try await radio.connect(id: card.id, generation: epoch)
            guard native.generation == epoch else { await native.close(); throw ConnectionIssue.staleReply }
            if let timings, let began { try? await timings.record(.init(scope: scope, phase: .connection, began: began, ended: await timings.now(), succeeded: true)) }
            let link = ProbeLink(generation: generation, physical: native, card: card, radio: radio, credentials: credentials, timings: timings, timingScope: scope, readFailures: readFailures)
            links[generation] = link
            await link.observe()
            return link
        } catch {
            if let timings, let began { try? await timings.record(.init(scope: scope, phase: .connection, began: began, ended: await timings.now(), succeeded: false)) }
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
    public func link(for session: SessionContext) throws -> ProbeLink {
        guard let link = links[session.generation] else { throw ConnectionIssue.notReady }; return link
    }
}

// A logical coordinator lease owns successive physical epochs. Only this actor
// may rotate them; each control request uses a fresh physical link and normal
// authentication against the lease's verified SN. No native packet is relabelled
// without checking its physical epoch. Old observers are detached BEFORE close.
public actor ProbeLink: SessionLink {
    public nonisolated let generation: UUID
    private let card: AdvertisedCard
    private let radio: any BluetoothRadio
    private let credentials: ProbeCredentials
    private let timings: ProbeTimingRecorder?
    private let timingScope: ProbeTimingScope
    private let readFailures: ProbeReadFailureCollector
    private var readDiagnosticOperation: UUID?
    private var readDiagnosticPhase: ProbeReadFailureDiagnostic.Phase = .closeOld
    private var authBegan: Duration?
    private var authFinished = false
    private var physical: (any BluetoothConnection)?
    private var observer: Task<Void, Never>?
    private var closed = false
    private var reading = false
    private let events = AsyncStream<ConnectionNotice>.makeStream(bufferingPolicy: .bufferingNewest(8))
    init(generation: UUID, physical: any BluetoothConnection, card: AdvertisedCard, radio: any BluetoothRadio, credentials: ProbeCredentials, timings: ProbeTimingRecorder? = nil, timingScope: ProbeTimingScope = .batch, readFailures: ProbeReadFailureCollector = ProbeReadFailureCollector()) {
        self.generation = generation; self.physical = physical; self.card = card; self.radio = radio; self.credentials = credentials
        self.timings = timings; self.timingScope = timingScope; self.readFailures = readFailures
    }
    public func observe() {
        guard let physical else { return }
        let epoch = physical.generation
        observer = Task { [weak self] in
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
        if !authFinished, authBegan == nil { authBegan = await timings?.now() }
        return try await physical.writeAuthentication(encryptedBlock)
    }
    func finishAuthenticationTiming(succeeded: Bool) async {
        guard !authFinished else { return }; authFinished = true
        if let timings, let authBegan { try? await timings.record(.init(scope: timingScope, phase: .authentication, began: authBegan, ended: await timings.now(), succeeded: succeeded)) }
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
        // The probe does not expose unwindowed writes. Listing uses the narrow
        // readOnlyWindow boundary below; no download capability exists here.
        throw TransportFailure.forbiddenCommand
    }
    public func notices() -> AsyncStream<ConnectionNotice> { events.stream }
    public func close() async {
        guard !closed else { return }
        closed = true; observer?.cancel(); observer = nil
        await finishAuthenticationTiming(succeeded: false)
        let owned = physical; physical = nil
        events.continuation.finish()
        await owned?.close()
    }
    public func read(session: SessionContext, command: UInt16, body: Data) async throws -> [Data] {
        try Task.checkCancellation()
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard session.generation == generation, !closed, !reading else { throw ConnectionIssue.notReady }
        let diagnosticOperation = readFailures.begin()
        readDiagnosticOperation = diagnosticOperation; readDiagnosticPhase = .closeOld
        reading = true
        defer { reading = false; readDiagnosticOperation = nil }
        observer?.cancel(); observer = nil
        let old = physical; physical = nil
        await old?.close() // real disconnect barrier; native slot stays sealed on timeout
        do {
            try Task.checkCancellation()
            readDiagnosticPhase = .reconnect
            let radio = self.radio, id = card.id, epoch = UUID()
            let connectionBegan = await timings?.now()
            let next: any BluetoothConnection
            do {
                next = try await probeDeadline(.seconds(30), discard: { await $0.close() }) { try await radio.connect(id: id, generation: epoch) }
                if let timings, let connectionBegan { try? await timings.record(.init(scope: timingScope, phase: .connection, began: connectionBegan, ended: await timings.now(), succeeded: true)) }
            } catch {
                if let timings, let connectionBegan { try? await timings.record(.init(scope: timingScope, phase: .connection, began: connectionBegan, ended: await timings.now(), succeeded: false)) }
                throw error
            }
            guard next.generation == epoch else { await next.close(); throw ConnectionIssue.staleReply }
            guard !closed else { await next.close(); throw ConnectionIssue.cancelled }
            physical = next
            readDiagnosticPhase = .reauthenticate
            let keys = try await credentials.keys(), card = self.card
            let facade = PhysicalAuthenticationLink(connection: next)
            let authenticationBegan = await timings?.now()
            do {
                _ = try await probeDeadline(.seconds(10)) { try await SessionAuthenticator.authenticate(card: card, link: facade, keys: keys, expectedIdentity: session.identity) }
                if let timings, let authenticationBegan { try? await timings.record(.init(scope: timingScope, phase: .authentication, began: authenticationBegan, ended: await timings.now(), succeeded: true)) }
            } catch {
                if let timings, let authenticationBegan { try? await timings.record(.init(scope: timingScope, phase: .authentication, began: authenticationBegan, ended: await timings.now(), succeeded: false)) }
                throw error
            }
            try Task.checkCancellation()
            guard !closed, physical?.generation == next.generation else { throw ConnectionIssue.staleReply }
            readDiagnosticPhase = command == 0x42 ? .readCountWindow : command == 0x43 ? .readListWindow : .readStatusWindow
            observe()
            let result = try await next.readOnlyWindow(command: command, body: body)
            try Task.checkCancellation()
            guard !closed, physical?.generation == next.generation else { throw ConnectionIssue.staleReply }
            readFailures.succeeded(diagnosticOperation)
            return result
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
private struct PhysicalAuthenticationLink: SessionLink {
    let connection: any BluetoothConnection
    var generation: UUID { connection.generation }
    func writeAuthentication(_ encryptedBlock: Data, request: UUID) async throws -> SendOutcome { try await connection.writeAuthentication(encryptedBlock) }
    func readAuthentication() async throws -> GenerationPacket {
        let packet = try await connection.readAuthentication()
        guard packet.generation == generation else { throw ConnectionIssue.staleReply }
        return GenerationPacket(generation: generation, bytes: packet.bytes)
    }
    func writeControl(_ encodedFrame: Data, request: UUID) throws -> SendOutcome { throw TransportFailure.forbiddenCommand }
    func notices() -> AsyncStream<ConnectionNotice> { AsyncStream { $0.finish() } }
    func close() async { await connection.close() }
}
protocol ProbeDeadlineClock: Sendable { func wait(_ duration: Duration) async throws }
struct ContinuousProbeDeadlineClock: ProbeDeadlineClock {
    func wait(_ duration: Duration) async throws { try await ContinuousClock().sleep(for: duration) }
}
private final class ProbeDeadlineLatch<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var waiting: CheckedContinuation<Value, any Error>?
    private var tasks: [Task<Void, Never>] = []
    func attach(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock(); let resolved = result
        if resolved == nil { waiting = continuation }
        lock.unlock(); if let resolved { continuation.resume(with: resolved) }
    }
    func track(_ task: Task<Void, Never>) {
        lock.lock(); let finished = result != nil
        if !finished { tasks.append(task) }; lock.unlock()
        if finished { task.cancel() }
    }
    @discardableResult func resolve(_ value: Result<Value, any Error>) -> Bool {
        lock.lock(); guard result == nil else { lock.unlock(); return false }
        result = value; let continuation = waiting; waiting = nil
        let running = tasks; tasks.removeAll(); lock.unlock()
        continuation?.resume(with: value); for task in running { task.cancel() }; return true
    }
}
func probeDeadline<T: Sendable>(_ duration: Duration, clock: any ProbeDeadlineClock = ContinuousProbeDeadlineClock(),
    discard: @escaping @Sendable (T) async -> Void = { _ in },
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let latch = ProbeDeadlineLatch<T>()
    let value = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            latch.attach(continuation)
            let work = Task<Void, Never> {
                do {
                    try Task.checkCancellation()
                    let result = try await operation()
                    if !latch.resolve(.success(result)) { await discard(result) }
                } catch { latch.resolve(.failure(error)) }
            }
            latch.track(work)
            let timer = Task<Void, Never> {
                do { try await clock.wait(duration); try Task.checkCancellation(); latch.resolve(.failure(ProtocolFailure.timeout)) }
                catch { if !Task.isCancelled { latch.resolve(.failure(error)) } }
            }
            latch.track(timer)
        }
    } onCancel: { latch.resolve(.failure(CancellationError())) }
    // Cancellation can win just after work has transferred ownership to this
    // continuation but before its caller resumes. Dispose that value as well.
    if Task.isCancelled { await discard(value); throw CancellationError() }
    return value
}

public struct ProbeListingAdapter: ListingAdapter {
    public let sessions: SessionCoordinator
    public let connections: ProbeConnectionAdapter
    public init(sessions: SessionCoordinator, connections: ProbeConnectionAdapter) { self.sessions = sessions; self.connections = connections }
    private func read(_ request: ListingRequest, command: UInt16, body: Data) async throws -> [Data] {
        try await sessions.verify(request.session)
        let link = try await connections.link(for: request.session)
        let data = try await link.read(session: request.session, command: command, body: body)
        try await sessions.verify(request.session)
        return data
    }
    public func independentCount(_ request: ListingRequest) async throws -> ListingCountReply {
        let packets = try await read(request, command: 0x42, body: Data())
        var decoder = FrameDecoder(), count: Int?, free: UInt32?
        for packet in packets {
            for frame in try decoder.append(packet) {
                guard frame.command == 0x42, frame.body.count == 12 else { throw ConnectionIssue.invalidReply }
                let bytes = Array(frame.body)
                func word(_ offset: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) } }
                let next = Int(word(0)), available = word(4)
                if let count, count != next { throw ListingFailure.countChanged }
                if let free, free != available { throw ListingFailure.countChanged }
                count = next; free = available
                // Last four bytes remain UNKNOWN. They never imply recording,
                // idle, corruption or permission to download.
            }
        }
        try decoder.finish()
        guard let count else { throw ListingFailure.unknownCount }
        return ListingCountReply(request: request, count: count)
    }
    public func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        var body = Data()
        for number in [request.range.lowerBound, request.range.upperBound] {
            guard (1...ReceiveLimits.maximumListCount).contains(number) else { throw TransportFailure.invalidRequest }
            for offset in 0..<4 { body.append(UInt8(truncatingIfNeeded: UInt32(number) >> (offset * 8))) }
        }
        let data = try await read(request.binding, command: 0x43, body: body)
        return ListingWindowReply(request: request, notifications: data, windowEnded: true)
    }
}
