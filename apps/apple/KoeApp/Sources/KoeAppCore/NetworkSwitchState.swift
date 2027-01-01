import KoeTransport

public enum SwitchPhase: Equatable, Sendable {
    case idle
    /// Reads the current state before asking.
    case looking
    /// Asks the user. Nothing has been done yet.
    case confirming([SwitchNote])
    /// Nothing was changed.
    case refused(SwitchRefusal)
    /// Records the original state, then opens the hotspot.
    case preparing
    case joining(JoinStatus)
    /// The card itself was recognised; the transfer runs.
    case connected
    case closing
    case restoring
    case finished(SwitchReport)
}

/// Something the user should know before agreeing.
public enum SwitchNote: CaseIterable, Sendable { case wifiOff, otherNetwork, vpn, similarRange }

public enum SwitchRefusal: CaseIterable, Sendable { case noAdapter, severalAdapters, unsettled, notRecorded }

/// What is seen while the user is asked to join the hotspot.
public enum JoinStatus: CaseIterable, Sendable {
    case waiting, wifiOff, noAddress, cannotTell
    /// The network from before looks like the card, and nothing has changed yet.
    case similarRange
    case checking
    case notCard, localNetworkDenied, unreachable
}

public enum SwitchEnding: CaseIterable, Sendable {
    case done, cancelled, notOpened, notJoined
    /// Left over from an earlier run of the App.
    case lastTime
}

public enum HotspotEnd: CaseIterable, Sendable {
    case closed, notOpened, stillOpen, unknown

    init(_ closure: HotspotClosure) {
        switch closure {
        case .closed: self = .closed
        case .notOpened: self = .notOpened
        case .stillOpen: self = .stillOpen
        case .unknown: self = .unknown
        }
    }
}

public enum InternetAnswer: CaseIterable, Sendable {
    /// macOS reports a usable network. No website was asked.
    case reported
    case unavailable, unknown
}

/// The results, each found on its own.
public struct SwitchReport: Equatable, Sendable {
    public let ending: SwitchEnding
    /// `nil` after a restart: koe does not know.
    public let hotspot: HotspotEnd?
    public let left: SwitchAnswer
    public let original: OriginalNetwork
    public let internet: InternetAnswer
}

// MARK: What the transfer provides

/// The answer to whether the other side speaks the card's file protocol.
enum CardCheck: Sendable { case card, notCard, unreachable, localNetworkDenied }

/// The card's hotspot and the transfer over it, provided by whoever starts a switch.
/// The steps are called one at a time, in this order; `close` always comes last, and may
/// be called again when it was not confirmed.
///
/// Cancelling the switch cancels the task of `open`, `check` or `use`. Each of them has to
/// return soon after that, and by itself within a limited time, except `use`.
protocol CardHotspot: Sendable {
    func open() async throws
    /// Asks over Wi-Fi only. `card` needs a reply that fits the card's protocol; an open
    /// port is not enough.
    func check() async -> CardCheck
    /// Returns when the transfer has ended, for whatever reason, and its sockets are closed.
    func use() async
    func close() async -> HotspotClosure
}
