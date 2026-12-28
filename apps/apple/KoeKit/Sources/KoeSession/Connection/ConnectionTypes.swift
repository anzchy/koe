import Foundation
import KoeTransport

public enum ConnectionIssue: Error, Equatable, Sendable {
    case bluetoothOff, permissionDenied, noDevice, ambiguousCandidates, invalidSelection
    case busy, cancelled, scanTimeout, connectionTimeout, authenticationTimeout
    case connectionFailed, interrupted, invalidReply, staleReply, unverifiedFirmware
    case firmwareConflict, identityConflict, missingSerial, invalidSerial, identityChanged
    case missingCredential, invalidCredential, authenticationRejected, authenticationNotSent
    case sendUnknown, alreadyAttempted, notReady, weakIdentityNotPermitted, cryptoUnavailable
}

public enum ConnectionStatus: Equatable, Sendable {
    case idle, waitingForPermission, scanning(attempt: Int), selectionRequired(count: Int)
    case connecting(attempt: Int), authenticating, ready, disconnected
    case failed(ConnectionIssue)
}

public enum RadioAvailability: Sendable { case available, authorizationPending, denied, poweredOff }
public enum ConnectionAdapterKind: Sendable { case device, synthetic }

public enum ConnectionScanEvent: Sendable {
    case started(generation: UUID)
    case discovered(generation: UUID, card: AdvertisedCard)
}

public struct AdvertisedCard: Equatable, Sendable {
    // This opaque discovery token is not a verified serial or long-term identity.
    public let id: UUID
    public let name: String?
    public let companyID: UInt16?
    public let manufacturerData: Data?
    public init(id: UUID = UUID(), name: String?, companyID: UInt16?, manufacturerData: Data?) {
        self.id = id; self.name = name; self.companyID = companyID; self.manufacturerData = manufacturerData
    }
}

public struct GenerationPacket: Sendable {
    public let generation: UUID
    public let bytes: Data
    public init(generation: UUID, bytes: Data) { self.generation = generation; self.bytes = bytes }
}

public struct LegacyDeviceEvidence: Sendable {
    public let generation: UUID
    public let deviceInformation: Data?
    public let serialReply: Data?
    public init(generation: UUID, deviceInformation: Data? = nil, serialReply: Data? = nil) {
        self.generation = generation; self.deviceInformation = deviceInformation; self.serialReply = serialReply
    }
}

public struct ConnectionNotice: Sendable {
    public enum Kind: Sendable { case disconnected, permissionLost, bluetoothOff }
    public let generation: UUID
    public let kind: Kind
    public init(generation: UUID, kind: Kind) { self.generation = generation; self.kind = kind }
}

public protocol SessionLink: Sendable {
    var generation: UUID { get }
    func writeAuthentication(_ encryptedBlock: Data, request: UUID) async throws -> SendOutcome
    func readAuthentication() async throws -> GenerationPacket
    func legacyEvidence() async throws -> LegacyDeviceEvidence
    func writeControl(_ encodedFrame: Data, request: UUID) async throws -> SendOutcome
    func notices() async -> AsyncStream<ConnectionNotice>
    // Generation is immutable per handle. Close is idempotent and must perform
    // generation-bound teardown even from a cancelled task; never close a newer link.
    func close() async
}

extension SessionLink {
    public func legacyEvidence() async throws -> LegacyDeviceEvidence { throw ConnectionIssue.unverifiedFirmware }
}

public protocol ConnectionAdapter: Sendable {
    var kind: ConnectionAdapterKind { get }
    func availability() async -> RadioAvailability
    func waitForAuthorization() async throws -> RadioAvailability
    // The coordinator owns the ONLY window deadline. Report started after the
    // radio scan is active, then discoveries immediately, before buffering or
    // scheduling asynchronous work. Cancellation must stop this generation's
    // scan. Do not run a second window timer or delay discoveries until return.
    // An early normal return explicitly completes this window; a scan that
    // never starts is a timeout, not evidence that no devices were present.
    func scan(window: Duration, generation: UUID,
              report: @escaping @Sendable (ConnectionScanEvent) -> Void) async throws
    // Link acquisition only: do not perform application-protocol writes here.
    // On failure/cancellation the adapter owns attempt cleanup; a late returned
    // link is also closed by the coordinator's deadline/discard path.
    func connect(to card: AdvertisedCard, generation: UUID) async throws -> any SessionLink
}

public protocol SessionTimeSource: Sendable {
    func now() async -> Duration
    func sleep(until deadline: Duration) async throws
}

public struct ContinuousSessionTime: SessionTimeSource {
    private let start = ContinuousClock.now
    public init() {}
    public func now() async -> Duration { start.duration(to: .now) }
    public func sleep(until deadline: Duration) async throws {
        try await ContinuousClock().sleep(until: start.advanced(by: deadline))
    }
}

public struct ConnectionTiming: Sendable {
    public let scan: Duration
    public let connect: Duration
    public let authentication: Duration
    public init(scan: Duration = .seconds(15), connect: Duration = .seconds(30), authentication: Duration = .seconds(10)) throws {
        guard scan > .zero, connect > .zero, authentication > .zero else { throw ConnectionIssue.invalidReply }
        self.scan = scan; self.connect = connect; self.authentication = authentication
    }
}

public struct SessionKeyMaterial: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let deviceBytes: Data
    let transportBytes: Data
    public init(device: Data, transport: Data) throws {
        guard device.count == 16, transport.count == 16 else { throw ConnectionIssue.invalidCredential }
        deviceBytes = device; transportBytes = transport
    }
    public var description: String { "<redacted session key material>" }
    public var debugDescription: String { description }
}
