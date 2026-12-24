import Foundation
import KoeProtocol

public enum BluetoothAvailability: Sendable { case available, pending, denied, poweredOff }
public enum BluetoothFailure: Error, Equatable, Sendable {
    case unavailable, denied, poweredOff, disconnected, busy, staleGeneration, invalidGATT, invalidAuthentication
    case unexpectedResponse, incompleteWindow, responseLimit, unconfirmedWrite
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
public protocol BluetoothConnection: Sendable {
    var generation: UUID { get }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome
    func readAuthentication() async throws -> BluetoothPacket
    // One control response window per physical connection. No protocol terminal
    // marker is known: collect the entire fixed window, never a silence timeout.
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data]
    func notices() async -> AsyncStream<BluetoothNotice>
    func close() async
}
public protocol BluetoothRadio: Sendable {
    func availability() async -> BluetoothAvailability
    func waitForAuthorization() async throws -> BluetoothAvailability
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection
}

// Pure receive boundary shared by the native driver and offline tests. Every
// byte belongs to a physical epoch; no command or wrong-epoch data is discarded
// as if it proved a complete list. Unexpected frames (including late download
// frames/errors) fail closed, even after one or more successful frames.
public struct BluetoothReadWindow: Sendable {
    private let generation: UUID
    private let command: UInt16
    private var decoder = FrameDecoder()
    private var responses: [Data] = []
    private var byteCount = 0
    private var bodyCount = 0
    private var failure: (any Error)?
    public init(generation: UUID, command: UInt16, body: Data) throws {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        self.generation = generation; self.command = command
    }
    public mutating func append(_ packet: BluetoothPacket) throws {
        if let failure { throw failure }
        do {
            guard packet.generation == generation else { throw BluetoothFailure.staleGeneration }
            byteCount += packet.bytes.count
            guard byteCount <= ReceiveLimits.maximumWindowBodyBytes + 12 * ReceiveLimits.maximumWindowFrames else { throw BluetoothFailure.responseLimit }
            for frame in try decoder.append(packet.bytes) {
                bodyCount += frame.body.count
                guard bodyCount <= ReceiveLimits.maximumWindowBodyBytes else { throw BluetoothFailure.responseLimit }
                guard frame.command == command else { throw BluetoothFailure.unexpectedResponse }
                responses.append(try frame.encoded())
                guard responses.count <= ReceiveLimits.maximumWindowFrames else { throw BluetoothFailure.responseLimit }
            }
        } catch { failure = error; throw error }
    }
    public mutating func finish(windowEnded: Bool) throws -> [Data] {
        if let failure { throw failure }
        guard windowEnded else { throw BluetoothFailure.incompleteWindow }
        try decoder.finish()
        guard !responses.isEmpty else { throw ProtocolFailure.timeout }
        return responses
    }
}

// Queue-confined native resource ownership, deliberately independent of any
// CoreBluetooth object. The driver and offline state-machine tests use this
// same retirement path, including all continuations and stream termination.
final class BluetoothConnectionWaiters {
    let notices = AsyncStream<BluetoothNotice>.makeStream(bufferingPolicy: .bufferingNewest(8))
    var acquisition: CheckedContinuation<any BluetoothConnection, any Error>?
    var reader: CheckedContinuation<BluetoothPacket, any Error>?
    var window: CheckedContinuation<[Data], any Error>?
    var closers: [CheckedContinuation<Void, Never>] = []
    func failOperations(_ error: any Error) {
        let acquisition = acquisition; self.acquisition = nil; acquisition?.resume(throwing: error)
        let reader = reader; self.reader = nil; reader?.resume(throwing: error)
        let window = window; self.window = nil; window?.resume(throwing: error)
    }
    func finish(_ error: any Error, notice: BluetoothNotice = .disconnected) {
        failOperations(error)
        notices.continuation.yield(notice); notices.continuation.finish()
        let waiting = closers; closers.removeAll(); for c in waiting { c.resume() }
    }
}
protocol BluetoothOwnedConnection: AnyObject {
    var generation: UUID { get }
    var closing: Bool { get set }
    var pending: BluetoothConnectionWaiters { get }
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
}
final class BluetoothDriverLifecycle<Manager: AnyObject, Peer: AnyObject, Connection: BluetoothOwnedConnection> {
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
              connection == nil || connection?.closing == true else { throw BluetoothFailure.busy }
        waitingConnect = request
    }
    func acquireWaiting(manager: Manager, peer: Peer) throws -> BluetoothPendingConnect? {
        guard accepts(manager: manager), connection == nil else { return nil }
        guard permits(peer) else { throw BluetoothFailure.staleGeneration }
        let waiting = waitingConnect; waitingConnect = nil; return waiting
    }
    @discardableResult func disconnected(generation: UUID) -> Bool {
        guard let owned = connection, owned.generation == generation else { return false }
        connection = nil; owned.closing = true; owned.pending.finish(BluetoothFailure.disconnected)
        return true
    }
    func retire(_ error: any Error, resolution: BluetoothAvailability? = nil,
                notice: BluetoothNotice = .disconnected, preserveWaitingConnect: Bool = false) -> BluetoothRetiredResources<Manager, Peer, Connection> {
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
        return retire(error, resolution: condition.resolution, notice: condition.notice)
    }
}
