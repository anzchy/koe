import Foundation
import KoeProtocol

public enum BluetoothAvailability: Sendable { case available, pending, denied, poweredOff }
public enum BluetoothFailure: Error, Equatable, Sendable {
    case unavailable, denied, poweredOff, disconnected, busy, staleGeneration, invalidGATT, invalidAuthentication
    case unexpectedResponse, incompleteWindow, responseLimit, unconfirmedWrite
}
// A fixed vocabulary snapshot: no request identity, object, payload or error
// object crosses this boundary. It describes observed guards, not root cause.
public struct BluetoothConnectionDiagnostic: Equatable, Sendable {
    public enum Stage: String, Sendable {
        case preflight, enqueue, peerLookup = "peer_lookup", acquire, connectGATT = "connect_gatt", controller, callback, notification, retirement, cancellation
    }
    public enum Reason: String, Sendable {
        case selectedMissing = "selected_missing", scanActive = "scan_active", waiterPresent = "waiter_present", liveSlot = "live_slot"
        case retrieveEmpty = "retrieve_empty", quarantinedPeer = "quarantined_peer", cancelled
        case controllerPoweredOff = "controller_powered_off", controllerDenied = "controller_denied"
        case controllerUnsupported = "controller_unsupported", controllerResetting = "controller_resetting"
        case gattServices = "gatt_services", gattCharacteristics = "gatt_characteristics", gattSubscription = "gatt_subscription"
        case nativeConnectFailed = "native_connect_failed", nativeDisconnected = "native_disconnected", invalidNotification = "invalid_notification", retired, other
    }
    public enum Code: String, Sendable {
        case cancelled, unavailable, denied, poweredOff = "powered_off", disconnected, busy
        case staleGeneration = "stale_generation", invalidGATT = "invalid_gatt", invalidAuthentication = "invalid_authentication"
        case unexpectedResponse = "unexpected_response", incompleteWindow = "incomplete_window", responseLimit = "response_limit", unconfirmedWrite = "unconfirmed_write"
        case malformedFrame = "malformed_frame", oversizedBody = "oversized_body", badCRC = "bad_crc", truncated
        case invalidList = "invalid_list", unknownCount = "unknown_count", incompleteList = "incomplete_list", timeout, other
    }
    public enum RetireReason: String, Sendable {
        case closeBarrierTimeout = "close_barrier_timeout", downloadBarrierTimeout = "download_barrier_timeout"
        case controllerPoweredOff = "controller_powered_off", controllerDenied = "controller_denied"
        case controllerUnsupported = "controller_unsupported", controllerResetting = "controller_resetting"
        case transportFailure = "transport_failure", cancellation
    }
    public let stage: Stage
    public let reason: Reason
    public let errorCode: Code
    public let connectSubmitted: Bool
    // Latest known retirement when this failure was latched. It may be from
    // earlier work or the same terminal event; it is never a causal assertion.
    public let lastRetireReason: RetireReason?
    public let elapsedMilliseconds: Int
    public init(stage: Stage, reason: Reason, errorCode: Code, connectSubmitted: Bool,
                lastRetireReason: RetireReason?, elapsedMilliseconds: Int) {
        self.stage = stage; self.reason = reason; self.errorCode = errorCode
        self.connectSubmitted = connectSubmitted; self.lastRetireReason = lastRetireReason
        self.elapsedMilliseconds = min(86_400_000, max(0, elapsedMilliseconds))
    }
}

// All mutable fields are protected by this short-lived lock. The getter never
// waits for the driver queue, native callbacks, or connection cleanup.
final class BluetoothConnectionDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var operation: UUID?
    private var generation: UUID?
    private var began = ContinuousClock.now
    private var connectSubmitted = false
    private var lastRetirement: BluetoothConnectionDiagnostic.RetireReason?
    private var value: BluetoothConnectionDiagnostic?
    func begin(generation: UUID) -> UUID {
        lock.withLock {
            let token = UUID(); operation = token; self.generation = generation
            began = .now; connectSubmitted = false; value = nil
            return token
        }
    }
    func submitted(_ token: UUID) {
        lock.withLock { if operation == token { connectSubmitted = true } }
    }
    func failed(_ token: UUID, stage: BluetoothConnectionDiagnostic.Stage, reason: BluetoothConnectionDiagnostic.Reason, error: any Error) {
        let code = Self.code(error)
        lock.withLock {
            guard operation == token else { return }
            let elapsed = began.duration(to: .now).components
            let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            value = BluetoothConnectionDiagnostic(stage: stage, reason: reason, errorCode: code,
                connectSubmitted: connectSubmitted, lastRetireReason: lastRetirement,
                elapsedMilliseconds: Int(min(86_400_000, max(0, milliseconds))))
            operation = nil // first accepted failure seals this per-call token
        }
    }
    func succeeded(_ token: UUID) {
        lock.withLock {
            guard operation == token else { return }
            operation = nil; value = nil
        }
    }
    func retired(_ reason: BluetoothConnectionDiagnostic.RetireReason) {
        // Keep one history scalar for the next failure. Never rewrite an
        // already latched snapshot, including one owned by a newer request.
        lock.withLock { lastRetirement = reason }
    }
    func reset() {
        lock.withLock { operation = nil; generation = nil; value = nil; connectSubmitted = false }
    }
    func snapshot(for generation: UUID) -> BluetoothConnectionDiagnostic? {
        lock.withLock { self.generation == generation ? value : nil }
    }
    private static func code(_ error: any Error) -> BluetoothConnectionDiagnostic.Code {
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
        return .other
    }
}

public struct BluetoothAdvertisement: Equatable, Sendable {
    public let id: UUID
    public let name: String?
    public let companyID: UInt16?
    public let manufacturerData: Data?
    public init(id: UUID, name: String?, companyID: UInt16?, manufacturerData: Data?) {
        self.id = id; self.name = name; self.companyID = companyID; self.manufacturerData = manufacturerData
    }
}
public enum BluetoothScanEvent: Sendable {
    case started(UUID)
    case discovered(UUID, BluetoothAdvertisement)
}
public enum BluetoothNotice: Sendable { case disconnected, permissionLost, poweredOff }
public struct BluetoothPacket: Sendable {
    public let generation: UUID
    public let bytes: Data
    public init(generation: UUID, bytes: Data) { self.generation = generation; self.bytes = bytes }
}
// Asked with every whole reply frame received so far. It runs on the transport's own
// queue, so it must only compute; true means that nothing more is expected.
public typealias BluetoothWindowCheck = @Sendable ([Data]) -> Bool
public struct BluetoothWindowReply: Equatable, Sendable {
    public let replies: [Data]
    // The check ended the window before its time. The card may still be sending, so
    // the caller must close the connection now.
    public let endedEarly: Bool
    public init(replies: [Data], endedEarly: Bool) { self.replies = replies; self.endedEarly = endedEarly }
}
public protocol BluetoothConnection: Sendable {
    var generation: UUID { get }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome
    func readAuthentication() async throws -> BluetoothPacket
    // One control response window per physical connection. No protocol terminal
    // marker is known: collect the entire fixed window, never a silence timeout.
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data]
    // The same window, which may also end as soon as the requester's check accepts the
    // replies. Without a check, or while it refuses, the whole window is collected.
    func readOnlyWindow(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart
    // Called only after the command has actually been submitted by this
    // transport, never for preflight/authentication/not-sent failures.
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart
    // Reserves this authenticated connection for hotspot control until close().
    func hotspotLink() async throws -> any HotspotLink
    func notices() async -> AsyncStream<BluetoothNotice>
    func close() async
}
public extension BluetoothConnection {
    // An implementation that cannot end early keeps its whole window.
    func readOnlyWindow(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply {
        BluetoothWindowReply(replies: try await readOnlyWindow(command: command, body: body), endedEarly: false)
    }
    // Compatibility does NOT invent a marker for an old implementation.
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart { try await download(request) }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart { throw TransportFailure.forbiddenCommand }
    func hotspotLink() async throws -> any HotspotLink { throw TransportFailure.forbiddenCommand }
}
public protocol BluetoothRadio: Sendable {
    func availability() async -> BluetoothAvailability
    func waitForAuthorization() async throws -> BluetoothAvailability
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection
    func connectionDiagnostic(for generation: UUID) async -> BluetoothConnectionDiagnostic?
}
public extension BluetoothRadio {
    func connectionDiagnostic(for generation: UUID) async -> BluetoothConnectionDiagnostic? { nil }
}

// One decoder per physical epoch, shared by idle and request phases. Only
// fully validated 0x0140/0x0150 pushes are ignored. They consume the same byte,
// frame and body budgets and can never become request responses or list rows.
struct BluetoothControlReceiver: Sendable {
    private let generation: UUID
    private var command: UInt16?
    private var usedWindow = false
    private var decoder = FrameDecoder()
    private var responses: [Data] = []
    private var byteCount = 0
    private var bodyCount = 0
    private var frameCount = 0
    private var failure: (any Error)?
    init(generation: UUID) { self.generation = generation }
    mutating func beginWindow(command: UInt16, body: Data) throws {
        if let failure { throw failure }
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !usedWindow else { throw BluetoothFailure.busy }
        usedWindow = true; self.command = command
        // Keep the decoder and budgets: an idle push fragmented across this
        // boundary must still be checked, never dropped or relabelled.
    }
    mutating func takeDownload(_ request: BluetoothDownloadRequest) throws -> BluetoothDownloadReceiver {
        if let failure { throw failure }
        guard request.generation == generation else { throw BluetoothFailure.staleGeneration }
        guard !usedWindow, command == nil else { throw BluetoothFailure.busy }
        usedWindow = true
        return BluetoothDownloadReceiver(request: request, decoder: decoder, pushFrames: frameCount, pushBodyBytes: bodyCount)
    }
    mutating func takeHotspot() throws -> BluetoothHotspotReceiver {
        if let failure { throw failure }
        guard !usedWindow, command == nil else { throw BluetoothFailure.busy }
        usedWindow = true
        return BluetoothHotspotReceiver(generation: generation, decoder: decoder)
    }
    mutating func append(_ packet: BluetoothPacket) throws {
        if let failure { throw failure }
        do {
            guard packet.generation == generation else { throw BluetoothFailure.staleGeneration }
            byteCount += packet.bytes.count
            guard byteCount <= ReceiveLimits.maximumWindowBodyBytes + 12 * ReceiveLimits.maximumWindowFrames else { throw BluetoothFailure.responseLimit }
            for frame in try decoder.append(packet.bytes) {
                frameCount += 1; bodyCount += frame.body.count
                guard frameCount <= ReceiveLimits.maximumWindowFrames,
                      bodyCount <= ReceiveLimits.maximumWindowBodyBytes else { throw BluetoothFailure.responseLimit }
                if frame.command == 0x0140 || frame.command == 0x0150 { continue }
                guard let command, frame.command == command else { throw BluetoothFailure.unexpectedResponse }
                responses.append(try frame.encoded())
            }
        } catch { failure = error; throw error }
    }
    // Nil inside a frame: its rest may still contradict the replies.
    var settledReplies: [Data]? {
        failure == nil && command != nil && !decoder.hasPartialFrame && !responses.isEmpty ? responses : nil
    }
    mutating func finishWindow(windowEnded: Bool) throws -> [Data] {
        if let failure { throw failure }
        guard windowEnded, command != nil else { throw BluetoothFailure.incompleteWindow }
        try finishStream()
        guard !responses.isEmpty else { failure = ProtocolFailure.timeout; command = nil; throw ProtocolFailure.timeout }
        command = nil
        return responses
    }
    mutating func finishStream() throws {
        if let failure { throw failure }
        do { try decoder.finish() } catch { failure = error; throw error }
    }
}

// A hotspot connection stays open for a whole batch, so it stores nothing and has
// no cumulative budget. Only an exact one-byte 0/1 body is a hotspot answer.
// Other valid frames are ignored: dropping the connection over an unrelated
// notice would also lose the only way to switch the hotspot off.
struct BluetoothHotspotReceiver: Sendable {
    private let generation: UUID
    private var decoder: FrameDecoder
    private var submission: UUID?
    init(generation: UUID, decoder: FrameDecoder) { self.generation = generation; self.decoder = decoder }
    mutating func submitted(_ id: UUID) { submission = id }
    mutating func append(_ packet: BluetoothPacket) throws -> [HotspotReply] {
        guard packet.generation == generation else { throw BluetoothFailure.staleGeneration }
        return try decoder.append(packet.bytes).compactMap { frame in
            guard let submission, frame.command == HotspotCommandPolicy.command, frame.body.count == 1,
                  let value = frame.body.first, value <= 1 else { return nil }
            return HotspotReply(submission: submission, isOn: value == 1)
        }
    }
}

// Public request boundary retained for callers/tests; the native driver owns
// the same receiver from subscription time, so idle pushes use identical rules.
public struct BluetoothReadWindow: Sendable {
    private var receiver: BluetoothControlReceiver
    public init(generation: UUID, command: UInt16, body: Data) throws {
        receiver = BluetoothControlReceiver(generation: generation)
        try receiver.beginWindow(command: command, body: body)
    }
    public mutating func append(_ packet: BluetoothPacket) throws { try receiver.append(packet) }
    public mutating func finish(windowEnded: Bool) throws -> [Data] { try receiver.finishWindow(windowEnded: windowEnded) }
}

// Queue-confined native resource ownership, deliberately independent of any
// CoreBluetooth object. The driver and offline state-machine tests use this
// same retirement path, including all continuations and stream termination.
final class BluetoothConnectionWaiters {
    let notices = AsyncStream<BluetoothNotice>.makeStream(bufferingPolicy: .bufferingNewest(8))
    var acquisition: CheckedContinuation<any BluetoothConnection, any Error>?
    var reader: CheckedContinuation<BluetoothPacket, any Error>?
    var window: CheckedContinuation<BluetoothWindowReply, any Error>?
    var closers: [CheckedContinuation<Void, Never>] = []
    var download: AsyncThrowingStream<BluetoothDownloadEvent, Error>.Continuation?
    var hotspot: AsyncThrowingStream<HotspotReply, Error>.Continuation?
    func failOperations(_ error: any Error) {
        let acquisition = acquisition; self.acquisition = nil; acquisition?.resume(throwing: error)
        let reader = reader; self.reader = nil; reader?.resume(throwing: error)
        let window = window; self.window = nil; window?.resume(throwing: error)
        let download = download; self.download = nil; download?.finish(throwing: error)
        let hotspot = hotspot; self.hotspot = nil; hotspot?.finish(throwing: error)
    }
    func finish(_ error: any Error, notice: BluetoothNotice = .disconnected) {
        failOperations(error)
        notices.continuation.yield(notice); notices.continuation.finish()
        let waiting = closers; closers.removeAll(); for c in waiting { c.resume() }
    }
}
// The one control window of a physical connection, without CoreBluetooth or a clock:
// the driver calls it on its queue, and offline tests call it in virtual time. Every
// path takes `pending.window` before resuming it, so the first event settles the waiter.
final class BluetoothWindowReader {
    static let limitSeconds = 3.0
    let pending: BluetoothConnectionWaiters
    var control: BluetoothControlReceiver
    private var isComplete: BluetoothWindowCheck?
    private var endedEarly = false
    init(generation: UUID, pending: BluetoothConnectionWaiters = BluetoothConnectionWaiters()) {
        self.pending = pending; control = BluetoothControlReceiver(generation: generation)
    }
    func begin(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?,
               reply: CheckedContinuation<BluetoothWindowReply, any Error>) throws {
        try control.beginWindow(command: command, body: body)
        self.isComplete = isComplete; pending.window = reply
    }
    // The whole notification is checked first, so a contradiction inside it still counts.
    func append(_ packet: BluetoothPacket) throws {
        // The answer was accepted and the caller is closing this connection. Late bytes
        // belong to no request: they are dropped, not checked.
        guard !endedEarly else { return }
        try control.append(packet)
        guard let isComplete, pending.window != nil, let settled = control.settledReplies, isComplete(settled) else { return }
        let replies = try control.finishWindow(windowEnded: true)
        endedEarly = true
        settle(.success(BluetoothWindowReply(replies: replies, endedEarly: true)))
    }
    // The end of the full window. Nothing is left to do after any earlier end.
    func expire() throws {
        guard pending.window != nil else { return }
        do { settle(.success(BluetoothWindowReply(replies: try control.finishWindow(windowEnded: true), endedEarly: false))) }
        catch { settle(.failure(error)); throw error }
    }
    private func settle(_ result: Result<BluetoothWindowReply, any Error>) {
        let window = pending.window; pending.window = nil; isComplete = nil
        window?.resume(with: result)
    }
}
protocol BluetoothOwnedConnection: AnyObject {
    var generation: UUID { get }
    var closing: Bool { get set }
    var pending: BluetoothConnectionWaiters { get }
    var diagnosticToken: UUID? { get }
}
extension BluetoothOwnedConnection {
    var diagnosticToken: UUID? { nil }
}
enum BluetoothControllerCondition: CaseIterable, Sendable {
    case initializing, poweredOn, poweredOff, unauthorized, unsupported, resetting
    var failure: BluetoothFailure? {
        switch self {
        case .poweredOff: .poweredOff
        case .unauthorized, .unsupported: .denied
        case .resetting: .unavailable
        default: nil
        }
    }
    var resolution: BluetoothAvailability? {
        switch self {
        case .poweredOff: .poweredOff
        case .unauthorized, .unsupported: .denied
        default: nil
        }
    }
    var notice: BluetoothNotice {
        switch self { case .poweredOff: .poweredOff; case .unauthorized, .unsupported: .permissionLost; default: .disconnected }
    }
}
struct BluetoothRetiredResources<Manager, Peer, Connection> {
    let manager: Manager?
    let peers: [Peer]
    let connection: Connection?
}
struct BluetoothPendingConnect {
    let id: UUID
    let generation: UUID
    let continuation: CheckedContinuation<any BluetoothConnection, any Error>
    let cancelled: @Sendable () -> Bool
    let diagnosticToken: UUID?
    init(id: UUID, generation: UUID, continuation: CheckedContinuation<any BluetoothConnection, any Error>,
         cancelled: @escaping @Sendable () -> Bool, diagnosticToken: UUID? = nil) {
        self.id = id; self.generation = generation; self.continuation = continuation
        self.cancelled = cancelled; self.diagnosticToken = diagnosticToken
    }
}
final class BluetoothDriverLifecycle<Manager: AnyObject, Peer: AnyObject, Connection: BluetoothOwnedConnection> {
    let connectDiagnostics = BluetoothConnectionDiagnostics()
    var manager: Manager?
    var discovered: [UUID: Peer] = [:]
    var connection: Connection?
    var authorization: [UUID: CheckedContinuation<BluetoothAvailability, any Error>] = [:]
    var scanID: UUID?
    var scanReport: (@Sendable (BluetoothScanEvent) -> Void)?
    var scanReply: CheckedContinuation<Void, any Error>?
    var scanStarted = false
    var waitingConnect: BluetoothPendingConnect?
    // Keep retired peer objects alive: a new manager must supply a genuinely
    // different object, not an old peripheral relabelled with a new generation.
    private var quarantine: [Peer] = []
    func accepts(manager: Manager) -> Bool { manager === self.manager }
    func permits(_ peer: Peer) -> Bool { !quarantine.contains { $0 === peer } }
    func enqueue(_ request: BluetoothPendingConnect) throws {
        guard scanID == nil, waitingConnect == nil,
              connection == nil || connection?.closing == true else {
            if let token = request.diagnosticToken {
                let reason: BluetoothConnectionDiagnostic.Reason = scanID != nil ? .scanActive : waitingConnect != nil ? .waiterPresent : .liveSlot
                connectDiagnostics.failed(token, stage: .enqueue, reason: reason, error: BluetoothFailure.busy)
            }
            throw BluetoothFailure.busy
        }
        waitingConnect = request
    }
    func acquireWaiting(manager: Manager, peer: Peer) throws -> BluetoothPendingConnect? {
        guard accepts(manager: manager), connection == nil else { return nil }
        guard permits(peer) else {
            if let token = waitingConnect?.diagnosticToken {
                connectDiagnostics.failed(token, stage: .acquire, reason: .quarantinedPeer, error: BluetoothFailure.staleGeneration)
            }
            throw BluetoothFailure.staleGeneration
        }
        let waiting = waitingConnect; waitingConnect = nil; return waiting
    }
    @discardableResult func disconnected(generation: UUID, error: any Error = BluetoothFailure.disconnected,
                                        diagnosticReason: BluetoothConnectionDiagnostic.Reason = .nativeDisconnected) -> Bool {
        guard let owned = connection, owned.generation == generation else { return false }
        if owned.pending.acquisition != nil, let token = owned.diagnosticToken {
            connectDiagnostics.failed(token, stage: .callback, reason: diagnosticReason, error: error)
        }
        connection = nil; owned.closing = true; owned.pending.finish(error)
        return true
    }
    func retire(_ error: any Error, resolution: BluetoothAvailability? = nil,
                notice: BluetoothNotice = .disconnected, preserveWaitingConnect: Bool = false,
                diagnosticReason: BluetoothConnectionDiagnostic.RetireReason? = nil) -> BluetoothRetiredResources<Manager, Peer, Connection> {
        let retirementReason = diagnosticReason ?? (error is CancellationError ? .cancellation : .transportFailure)
        connectDiagnostics.retired(retirementReason)
        let stage: BluetoothConnectionDiagnostic.Stage
        let reason: BluetoothConnectionDiagnostic.Reason
        switch retirementReason {
        case .controllerPoweredOff: stage = .controller; reason = .controllerPoweredOff
        case .controllerDenied: stage = .controller; reason = .controllerDenied
        case .controllerUnsupported: stage = .controller; reason = .controllerUnsupported
        case .controllerResetting: stage = .controller; reason = .controllerResetting
        case .cancellation: stage = .cancellation; reason = .cancelled
        default: stage = .retirement; reason = .retired
        }
        if let owned = connection, owned.pending.acquisition != nil, let token = owned.diagnosticToken {
            connectDiagnostics.failed(token, stage: stage, reason: reason, error: error)
        }
        if !preserveWaitingConnect, let token = waitingConnect?.diagnosticToken {
            connectDiagnostics.failed(token, stage: stage, reason: reason, error: error)
        }
        let retired = BluetoothRetiredResources(manager: manager, peers: Array(discovered.values), connection: connection)
        manager = nil; discovered.removeAll(); connection = nil
        quarantine.append(contentsOf: retired.peers)
        scanID = nil; scanStarted = false; scanReport = nil
        let scan = scanReply; scanReply = nil; scan?.resume(throwing: error)
        let authorization = authorization; self.authorization.removeAll()
        for c in authorization.values {
            if let resolution { c.resume(returning: resolution) } else { c.resume(throwing: error) }
        }
        if let owned = retired.connection { owned.closing = true; owned.pending.finish(error, notice: notice) }
        if !preserveWaitingConnect {
            let waiting = waitingConnect; waitingConnect = nil; waiting?.continuation.resume(throwing: error)
        }
        return retired
    }
    func controllerChanged(_ condition: BluetoothControllerCondition) -> BluetoothRetiredResources<Manager, Peer, Connection>? {
        guard let error = condition.failure else { return nil }
        // Also applies AFTER started: no early return can turn a radio failure
        // into a successful empty scan window at the coordinator's deadline.
        let reason: BluetoothConnectionDiagnostic.RetireReason
        switch condition {
        case .poweredOff: reason = .controllerPoweredOff
        case .unauthorized: reason = .controllerDenied
        case .unsupported: reason = .controllerUnsupported
        case .resetting: reason = .controllerResetting
        default: return nil
        }
        return retire(error, resolution: condition.resolution, notice: condition.notice, diagnosticReason: reason)
    }
}
