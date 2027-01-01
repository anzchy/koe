import KoeTransport

public enum SwitchPhase: Equatable, Sendable {
    case idle
    /// The hotspot's login is not stored yet. Nothing was asked of the card.
    case enteringLogin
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
    /// The address fits the card, but also a network of the user. koe waits for the user's word.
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

/// What quitting does about the card's hotspot while a switch is not finished.
public enum QuitNotice: CaseIterable, Sendable {
    /// A step is running.
    case stopsAndCloses
    /// The closing was not confirmed, and is asked for once more.
    case closesAgain
    case alreadyClosed
    /// There is no connection that could close it: it was given up or lost, or the switch is
    /// left over from an earlier run.
    case cannotClose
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
///
/// `close` is never cancelled, and both the next step and quitting wait for it. So it has to
/// end by itself within a limited time, whatever the card or the connection does. KoeKit's
/// `HotspotController` and `CardHotspotConnection.end()` do: see `HotspotTiming`.
protocol CardHotspot: Sendable {
    func open() async throws
    /// Why nothing can be transferred any more, if the hotspot went away after `open`. Asked
    /// while the Mac has not joined, and answered at once without asking the card.
    func lost() async -> SwitchEnding?
    /// Asks over Wi-Fi only.
    func check() async -> CardCheck
    /// Returns when the transfer has ended, for whatever reason, and its sockets are closed.
    /// Calls `onCard` once a real reply has shown that the other side is the card.
    func use(onCard: @escaping @MainActor @Sendable () -> Void) async
    /// Must return within a limited time, with `unknown` if nothing was confirmed.
    func close() async -> HotspotClosure
    /// Follows each `close`, with its result. Gives up the connection if nothing more can be
    /// asked of it, under the same limits as `close`.
    func closed(_ closure: HotspotClosure) async
    /// Whether `close` can still reach the card. Answered at once, for the question before
    /// quitting.
    @MainActor var canClose: Bool { get }
    /// The switch ended before `open`. None of the steps above was or will be called.
    @MainActor func unused()
}

extension CardHotspot {
    func lost() async -> SwitchEnding? { nil }
    func closed(_ closure: HotspotClosure) async {}
    @MainActor var canClose: Bool { true }
    @MainActor func unused() {}
}

/// What VoiceOver is told about a switch, at one moment.
public struct SwitchMoment: Equatable, Sendable {
    let phase: SwitchPhase
    let markerRemains: Bool
    /// Counted, because clearing the marker can fail again.
    let failedClearings: Int
    let isLoginUnreadable: Bool
}
