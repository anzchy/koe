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
