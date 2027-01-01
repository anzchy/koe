import Foundation
import KoeProtocol
import KoeTransport

/// Where and why the latest card read failed. Only this fixed vocabulary leaves
/// the module: no system error text, identifier or transport payload.
public struct CardReadFailure: Equatable, Sendable {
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
    public init(phase: Phase, errorCode: Code, elapsedMilliseconds: Int) {
        self.phase = phase; self.errorCode = errorCode; self.elapsedMilliseconds = elapsedMilliseconds
    }
}

// One bounded in-memory slot. A token prevents a late old window from
// publishing over an explicit reset or a newer successful window.
@_spi(CardAccess) public final class CardReadFailureCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var operation: UUID?
    private var began = ContinuousClock.now
    private var value: CardReadFailure?
    private var priority = -1
    public init() {}
    public func begin() -> UUID {
        lock.withLock {
            let token = UUID(); operation = token; began = .now; value = nil; priority = -1
            return token
        }
    }
    public func reset() { lock.withLock { operation = nil; value = nil; priority = -1 } }
    public func succeeded(_ token: UUID) {
        lock.withLock {
            guard operation == token else { return }
            // Seal the completed token but retain any terminal notice already
            // observed. Coordinator delivery may lag a successful window return.
            // Only an explicit reset or a new read may retire that evidence.
            operation = nil
            if value == nil { priority = -1 }
        }
    }
    public func failed(_ token: UUID, phase: CardReadFailure.Phase, error: any Error) {
        let code = Self.code(error)
        record(token, phase: phase, code: code, priority: code == .cancelled ? 0 : 2)
    }
    public func noticed(_ token: UUID, phase: CardReadFailure.Phase, kind: BluetoothNotice) {
        let code: CardReadFailure.Code
        switch kind { case .disconnected: code = .disconnected; case .permissionLost: code = .denied; case .poweredOff: code = .poweredOff }
        record(token, phase: phase, code: code, priority: 1)
    }
    private func record(_ token: UUID, phase: CardReadFailure.Phase, code: CardReadFailure.Code, priority: Int) {
        lock.withLock {
            guard operation == token, priority > self.priority else { return }
            let elapsed = began.duration(to: .now).components
            let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            value = CardReadFailure(phase: phase, errorCode: code,
                elapsedMilliseconds: Int(min(86_400_000, max(0, milliseconds))))
            self.priority = priority
        }
    }
    public func snapshot() -> CardReadFailure? { lock.withLock { value } }
    private static func code(_ error: any Error) -> CardReadFailure.Code {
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
