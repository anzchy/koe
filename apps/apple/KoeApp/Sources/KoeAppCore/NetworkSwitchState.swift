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
    /// The card's port can be reached, so files are requested. That is no proof of the card.
    case connected
    /// The card itself has answered the first request.
    case confirmed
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
    /// Why the card's port could not be reached, as far as the system says.
    case refused, timedOut, notOverWiFi, localNetworkDenied, unreachable
}

public enum SwitchEnding: CaseIterable, Sendable {
    case done, cancelled, notOpened, notJoined
    /// Too much time had passed since the card's list was checked. Nothing was transferred.
    case expired
    /// The card turned its hotspot off, or the Bluetooth connection that holds it was lost.
    case hotspotLost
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

/// Whether the card's port can be reached. Nothing is sent, so this never names the card.
enum CardCheck: Equatable, Sendable {
    case reachable
    case refused, timedOut, notOverWiFi, localNetworkDenied, unreachable
    /// Asking again cannot help.
    case over(SwitchEnding)
}

/// Thrown by `open` when it knows more than that the hotspot did not open.
struct SwitchStopped: Error { let ending: SwitchEnding }

/// The card's hotspot and the transfer over it, provided by whoever starts a switch.
/// The steps are called one at a time, in this order; `close` always comes last, and may
/// be called again when it was not confirmed.
///
/// Cancelling the switch cancels the task of `open`, `check` or `use`. Each of them has to
/// return soon after that, and by itself within a limited time, except `use`.
protocol CardHotspot: Sendable {
    func open() async throws
    /// Asks over Wi-Fi only.
    func check() async -> CardCheck
    /// Returns when the transfer has ended, for whatever reason, and its sockets are closed.
    /// Calls `onCard` once a real reply has shown that the other side is the card.
    func use(onCard: @escaping @MainActor @Sendable () -> Void) async
    func close() async -> HotspotClosure
    /// The switch ended before `open`. None of the steps above was or will be called.
    @MainActor func unused()
}

extension CardHotspot {
    @MainActor func unused() {}
}
