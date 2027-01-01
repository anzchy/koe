import Foundation
import KoeSession

public enum CardPhase: Equatable, Sendable {
    case idle, scanning
    /// Cards were found. `CardModel.selected` is the highlighted one.
    case choosing
    case enteringKey
    case connecting
    case connected(ConnectedCard)
    case problem(CardProblem)
}

public struct ConnectedCard: Equatable, Sendable {
    public let name: String
    public let firmware: String
    /// Verified by the card. It finds the card's hotspot login, and is never shown.
    let serial: String
}

public enum TransportState: Equatable, Sendable { case unknown, missing, ready }

/// A card seen in the latest scan.
public struct NearbyCard: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    /// Identifies the card in its broadcast. `nil` if the firmware is not a verified one.
    let marker: String?

    init(_ card: AdvertisedCard) {
        id = card.id
        name = card.name ?? "未命名录音卡"
        let isVerified = (try? DeviceEvidenceValidator.advertisement(card, adapterKind: .device)) != nil
        marker = isVerified ? card.manufacturerData?.prefix(6).map { String(format: "%02x", $0) }.joined() : nil
    }
}

/// Why there is no connection. Raw values are also the demo names.
public enum CardProblem: String, CaseIterable, Sendable {
    case bluetoothOff, permissionDenied, notFound, scanNotStarted
    case wrongKey, timeout, notVerified, notConnected, interrupted
    case unverifiedFirmware, differentCard, keychainUnreadable, unknown
    /// The card stopped answering while its list was read, which ended the connection.
    case listTimeout
    /// An answer could not be understood while the list was read, which ended the connection.
    case listUnreadable

    /// Names a cause only where KoeKit or the keychain reported that cause.
    init(_ error: any Error, whileScanning: Bool = false) {
        if error is CredentialFailure { self = .keychainUnreadable; return }
        let issue = error as? ConnectionIssue
        // While scanning there is no connection that could be lost or repeated.
        if whileScanning, let issue, [.interrupted, .invalidReply, .staleReply].contains(issue) {
            self = .scanNotStarted
            return
        }
        switch issue {
        case .bluetoothOff: self = .bluetoothOff
        case .permissionDenied: self = .permissionDenied
        case .noDevice, .invalidSelection: self = .notFound
        case .scanTimeout: self = .scanNotStarted
        case .authenticationRejected: self = .wrongKey
        case .connectionTimeout, .authenticationTimeout: self = .timeout
        case .connectionFailed: self = .notConnected
        case .interrupted: self = .interrupted
        case .unverifiedFirmware, .firmwareConflict: self = .unverifiedFirmware
        // `identityConflict` is left out: the card contradicts itself, and nothing was
        // compared with a saved serial number.
        case .identityChanged: self = .differentCard
        case .invalidReply, .staleReply, .missingSerial, .invalidSerial, .authenticationNotSent, .sendUnknown,
             .weakIdentityNotPermitted: self = .notVerified
        default: self = .unknown
        }
    }

    /// A connection that ended by itself. `reading` is the last failed read, if any.
    init(lost issue: ConnectionIssue, reading: CardReadFailure?) {
        switch reading?.errorCode {
        case .timeout: self = .listTimeout
        case .poweredOff: self = .bluetoothOff
        case .denied: self = .permissionDenied
        case .identityChanged: self = .differentCard
        case .malformedFrame, .oversizedBody, .badCRC, .truncated, .invalidList, .unknownCount, .incompleteList,
             .unexpectedResponse, .incompleteWindow, .responseLimit: self = .listUnreadable
        default: self.init(issue)
        }
    }
}

public enum CardAction: Equatable, Sendable {
    case openBluetoothSettings, openPrivacySettings
    case scanAgain, editKey, reconnect, chooseAnother, readAgain
}

/// The result of something the user did, shown beside the current state.
public enum CardNotice: Equatable, Sendable {
    case transportSaved, transportNotSaved
    case keySaved, keyReplaced
    /// Connected, but the keychain refused the key: first pairing, or a replacement.
    case keyNotSaved, newKeyNotSaved
    case oldKeyKept
    case disconnected
    /// A download has ended, and the connection with it.
    case downloadEnded
}

/// What the keychain has said about a key or the configuration. `number` is that of the notice.
struct KeychainAnswer: Equatable, Sendable {
    let notice: CardNotice
    let number: Int
}

/// What VoiceOver is told about the card, at one moment. Comparing two shows what is new.
public struct CardMoment: Equatable, Sendable {
    let phase: CardPhase
    let notice: CardNotice?
    let notices: Int
    let answer: KeychainAnswer?
    let isSavingKey: Bool
    let isDownloading: Bool
}

/// Why a stored value cannot be replaced now.
public enum CardEditLock: CaseIterable, Sendable { case busy, downloading, reading, unreadable, noTransport }

extension CardModel {
    public var transportLock: CardEditLock? {
        if isDownloading { return .downloading }
        if isBusy { return .busy }
        guard transport == .unknown else { return nil }
        return phase == .problem(.keychainUnreadable) ? .unreadable : .reading
    }
    /// The same for the key of a card, which is tried at once and so needs the configuration.
    public var keyLock: CardEditLock? { transportLock ?? (transport == .ready ? nil : .noTransport) }
}
