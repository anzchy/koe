import Foundation
import KoeProtocol
import KoeTransport
import KoeSession

// Optional compatibility seam; ordinary runners need not adopt diagnostics.
public protocol ProbeNativeConnectionDiagnosing: Sendable {
    func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic?
}
public extension ProbeNativeConnectionDiagnosing {
    func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic? { nil }
}

struct ProbeNativeDownloadContext: Sendable {
    let authorization: ProbeNativeDownloadAuthorization
    let card: AdvertisedCard
    let keys: SessionKeyMaterial
    var verifiedViews: [UUID: SessionContext]
    var revokedForDownload = false
    // Definite identity/firmware facts must survive Listing's generic transport
    // error vocabulary. Catalog revocation alone still permits read-only audit.
    var auditIdentityIssue: ProbeBatchIssue?
}
struct ProbeNativeDownloadRuntimeConnector: ProbeNativeDownloadConnecting {
    let runtime: ProbeRuntime
    func validate(_ authorization: ProbeNativeDownloadAuthorization, session: SessionContext) async throws { try await runtime.validateNativeDownload(authorization, session: session) }
    func acquire(_ authorization: ProbeNativeDownloadAuthorization, attempt: UUID) async throws -> ProbeNativeDownloadLease { try await runtime.acquireNativeDownload(authorization, attempt: attempt) }
    func release(_ authorization: ProbeNativeDownloadAuthorization, generation: UUID) async { await runtime.releaseNativeDownload(authorization, generation: generation) }
}
struct ProbeNativePhysicalAuthentication: SessionLink {
    let connection: any BluetoothConnection
    var generation: UUID { connection.generation }
    func writeAuthentication(_ encryptedBlock: Data, request: UUID) async throws -> SendOutcome { try await connection.writeAuthentication(encryptedBlock) }
    func readAuthentication() async throws -> GenerationPacket {
        let packet = try await connection.readAuthentication()
        guard packet.generation == generation else { throw BluetoothFailure.staleGeneration }
        return GenerationPacket(generation: generation, bytes: packet.bytes)
    }
    func writeControl(_ encodedFrame: Data, request: UUID) throws -> SendOutcome { throw TransportFailure.forbiddenCommand }
    func notices() -> AsyncStream<ConnectionNotice> { AsyncStream { $0.finish() } }
    func close() async { await connection.close() }
}
func probeOpenNative(radio: any BluetoothRadio, context: ProbeNativeDownloadContext,
                     timings: ProbeTimingRecorder?, scope: ProbeTimingScope, generation epoch: UUID) async throws -> ProbeNativeDownloadLease {
    if let timings {
        let point = await timings.now()
        // Acquiring a known selected peripheral does not scan or wait for a new
        // OS authorization dialog. These facts are not zero-duration samples.
        for phase in [ProbeTimingPhase.discovery, .authorizationWait] {
            try await timings.record(.init(scope: scope, phase: phase, began: point, ended: point, observation: .notOccurred))
        }
    }
    switch await radio.availability() {
    case .available: break
    case .poweredOff: throw ConnectionIssue.bluetoothOff
    case .pending, .denied: throw ConnectionIssue.permissionDenied
    }
    let began = await timings?.now()
    let physical: any BluetoothConnection
    do {
        physical = try await probeDeadline(.seconds(30), discard: { await $0.close() }) { try await radio.connect(id: context.card.id, generation: epoch) }
    } catch {
        if let timings, let began { try? await timings.record(ProbeTimingInterval(scope: scope, phase: .connection, began: began, ended: await timings.now(), succeeded: false)) }
        throw error
    }
    do {
        if let timings, let began { try await timings.record(ProbeTimingInterval(scope: scope, phase: .connection, began: began, ended: await timings.now(), succeeded: true)) }
        guard physical.generation == epoch else { throw BluetoothFailure.staleGeneration }
        let authBegan = await timings?.now()
        let identity: IdentityEvidence
        do {
            identity = try await probeDeadline(.seconds(10)) {
                try await SessionAuthenticator.authenticate(card: context.card, link: ProbeNativePhysicalAuthentication(connection: physical),
                    keys: context.keys, expectedIdentity: context.authorization.snapshot.session.identity)
            }
            if let timings, let authBegan { try await timings.record(ProbeTimingInterval(scope: scope, phase: .authentication, began: authBegan, ended: await timings.now(), succeeded: true)) }
        } catch {
            if let timings, let authBegan { try? await timings.record(ProbeTimingInterval(scope: scope, phase: .authentication, began: authBegan, ended: await timings.now(), succeeded: false)) }
            throw error
        }
        try Task.checkCancellation()
        return ProbeNativeDownloadLease(connection: physical, session: SessionContext(generation: epoch, identity: identity,
            firmware: context.authorization.snapshot.session.firmware))
    } catch { await physical.close(); throw error }
}
actor ProbeNativeAuditSession: SessionProviding {
    let runtime: ProbeRuntime
    let authorization: ProbeNativeDownloadAuthorization
    let value: SessionContext
    init(runtime: ProbeRuntime, authorization: ProbeNativeDownloadAuthorization) {
        self.runtime = runtime; self.authorization = authorization
        value = SessionContext(generation: UUID(), identity: authorization.snapshot.session.identity, firmware: authorization.snapshot.session.firmware)
    }
    func currentSession() async throws -> SessionContext { try await runtime.validateNativeAudit(authorization); return value }
    func verify(_ expected: SessionContext) async throws {
        try await runtime.validateNativeAudit(authorization)
        guard expected == value else { throw SessionFailure.staleSession }
    }
}
struct ProbeNativeAuditListing: ListingAdapter {
    let runtime: ProbeRuntime
    let authorization: ProbeNativeDownloadAuthorization
    func independentCount(_ request: ListingRequest) async throws -> ListingCountReply {
        let packets = try await runtime.nativeRead(authorization, command: 0x42, body: Data())
        var decoder = FrameDecoder(), observed: UInt32?, free: UInt32?
        for packet in packets {
            for frame in try decoder.append(packet) {
                guard frame.command == 0x42, frame.body.count == 12 else { throw BluetoothFailure.unexpectedResponse }
                let bytes = Array(frame.body)
                let next = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }
                let available = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[4 + $1]) << ($1 * 8) }
                if let observed, observed != next { throw ListingFailure.countChanged }
                if let free, free != available { throw ListingFailure.countChanged }
                observed = next; free = available // unknown trailer is never an idle/recording proof
            }
        }
        try decoder.finish()
        return ListingCountReply(request: request, count: observed.map(Int.init))
    }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        var body = Data()
        for value in [request.range.lowerBound, request.range.upperBound] {
            guard (1...ReceiveLimits.maximumListCount).contains(value) else { throw TransportFailure.invalidRequest }
            body.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: UInt32(value) >> ($0 * 8)) })
        }
        return ListingWindowReply(request: request, notifications: try await runtime.nativeRead(authorization, command: 0x43, body: body))
    }
}

func probeNativeAuditIdentityIssue(_ error: any Error) -> ProbeBatchIssue? {
    if let issue = error as? ProbeBatchIssue, issue == .identityChanged { return issue }
    if let issue = error as? ConnectionIssue,
       [.identityChanged, .identityConflict, .firmwareConflict, .unverifiedFirmware].contains(issue) { return .identityChanged }
    if let issue = error as? ProbeNativeDownloadFailure, issue == .identityChanged { return .identityChanged }
    return nil
}
