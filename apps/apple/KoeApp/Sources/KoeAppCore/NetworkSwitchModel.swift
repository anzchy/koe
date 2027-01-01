import Foundation
import Observation

/// Guides the user onto the card's hotspot and back to the network from before.
///
/// koe never joins, leaves or turns off a network itself. It asks the user, watches the
/// Wi-Fi state, and says what it can and cannot conclude from it.
@MainActor @Observable public final class NetworkSwitchModel {
    /// Equal readings needed in a row. One reading a second. After leaving, old addresses can
    /// stay for some seconds; ten is the estimate from docs/research/macos-wifi-switching.md.
    private static let readsToStart = 3
    private static let readsToFinish = 10
    /// How long the system may take to return to a known network.
    private static let returnLimit = 45
    private static let recheckLimit = 10
    /// How many readings pass before a card that did not answer is asked again.
    private static let readsBetweenChecks = 5
    /// How many checks in a row may stay without an answer before koe only asks when the user
    /// says so. Whatever has this address may be a device that is none of koe's business.
    private static let unansweredLimit = 3

    public private(set) var phase: SwitchPhase = .idle
    /// The hotspot's name and password for the Wi-Fi menu.
    public let login: HotspotLoginModel
    public let isDemo: Bool
    /// Clearing the marker failed, so the next start will ask again.
    public private(set) var markerRemains = false
    private var failedClearings = 0
    /// `nil` until the hotspot was asked to close, and after a restart.
    public private(set) var hotspotEnd: HotspotEnd?
    private var isHidden = false
    /// The card whose hotspot was on without the Mac reaching it, from joining until the
    /// switch is over. Its serial number, never shown.
    private var unreached: String?
    /// The app's download, which may use the login. Does not belong to the switch.
    @ObservationIgnored private weak var downloads: DownloadModel?
    /// Offered, and not begun yet. It is told when that will not happen any more.
    private var offered: (number: Int, hotspot: any CardHotspot)?
    @ObservationIgnored private var offers = 0
    /// What to begin once the hotspot's login is there. `nil` when nobody waits for it.
    private var afterLogin: (number: Int, next: @MainActor () -> Void)?
    /// A switch was begun and is not known to be over. True as long as the marker may exist.
    private var isUnfinished = false

    @ObservationIgnored private let reader: any NetworkReader
    @ObservationIgnored private let marker: any SwitchMarker
    @ObservationIgnored private let pause: Pause
    /// How many readings to wait for the user to join.
    @ObservationIgnored private let joinLimit: Int
    @ObservationIgnored private var hotspot: (any CardHotspot)?
    /// The serial number of its card.
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var before = OriginalWiFi(kind: .unclear)
    @ObservationIgnored private var ending = SwitchEnding.lastTime
    /// How many times the card was asked to close its hotspot and the asking has ended.
    @ObservationIgnored private var closings = 0
    @ObservationIgnored private var hasReadMarker = false
    @ObservationIgnored private var wantsCheck = false
    private(set) var isQuitting = false
    /// Everything happens in this chain, one step after the other.
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Cancels the running part of `work` that the user may cancel. What has to follow is
    /// never cancelled.
    @ObservationIgnored private var cancelStep: (() -> Void)?
    /// Cancelled before that part had begun, or while it runs.
    @ObservationIgnored private var isCancelWanted = false

    init(reader: any NetworkReader, marker: any SwitchMarker, login: HotspotLoginModel, pause: @escaping Pause,
         joinLimit: Int = 300, downloads: DownloadModel? = nil, isDemo: Bool = false) {
        self.reader = reader
        self.marker = marker
        self.login = login
        self.pause = pause
        self.joinLimit = joinLimit
        self.downloads = downloads
        self.isDemo = isDemo
        login.findLock = { [weak self] in self?.loginLock }
    }

    /// How the app really waits.
    static let realPause: Pause = { try? await Task.sleep(for: $0) }

    /// The real network and keychain, or simulated ones in demo mode. Touches neither yet.
    /// While `app` downloads, the hotspot's login cannot be replaced.
    public static func from(arguments: [String], app: AppModel) -> NetworkSwitchModel {
        from(arguments: arguments, downloads: app.downloads)
    }

    static func from(arguments: [String], downloads: DownloadModel? = nil) -> NetworkSwitchModel {
        #if DEBUG
        if let demo = DemoSwitches.model(arguments: arguments, downloads: downloads) { return demo }
        #endif
        let pause = realPause
        let login = HotspotLoginModel(store: KeychainCredentialStore(), pasteboard: SystemPasteboard(), pause: pause)
        return NetworkSwitchModel(reader: SystemNetworkReader(), marker: SwitchMarkerFile.standard, login: login, pause: pause,
                                  downloads: downloads)
    }

    /// Whether there is something to show.
    public var isPresented: Bool { phase != .idle && !isHidden }
    public var moment: SwitchMoment {
        SwitchMoment(phase: phase, markerRemains: markerRemains, failedClearings: failedClearings,
                     isLoginUnreadable: login.state == .unreadable)
    }
    /// Whether the window of the switch shows `login`. The settings then leave it to that to
    /// have messages read.
    public var showsLogin: Bool {
        guard isPresented else { return false }
        switch phase {
        case .enteringLogin, .confirming, .joining: return true
        default: return mayLoginBeWrong
        }
    }
    /// Whether quitting would leave the network in a state the user has to deal with.
    public var canQuit: Bool { !isUnfinished }
    /// Whether a new switch can be offered. An earlier one has to be settled first.
    public var canOffer: Bool { phase == .idle && offered == nil && afterLogin == nil && !isQuitting }
    /// Whether a transfer waits for the hotspot's login, which the keychain may ask the user about.
    public var isPreparingLogin: Bool { afterLogin != nil }
    /// Whether a switch is going on, up to its result.
    public var isSwitching: Bool {
        switch phase {
        case .looking, .confirming, .preparing, .joining, .connected, .confirmed, .closing, .restoring: true
        case .idle, .enteringLogin, .refused, .finished: false
        }
    }
    /// What to tell the user who quits although `canQuit` is false.
    public var quitNotice: QuitNotice {
        guard let hotspot else { return .cannotClose }
        if hotspotEnd != nil, !isClosingUnconfirmed { return .alreadyClosed }
        guard hotspot.canClose else { return .cannotClose }
        return hotspotEnd == nil ? .stopsAndCloses : .closesAgain
    }
    /// Whether `recheck` can still ask the card to close a hotspot that may be open.
    var canCloseAgain: Bool { isClosingUnconfirmed && hotspot?.canClose == true }
    /// The card was asked to close its hotspot, but did not confirm it.
    private var isClosingUnconfirmed: Bool { hotspotEnd == .stillOpen || hotspotEnd == .unknown }

    // MARK: The hotspot's login

    /// While the user is asked whether to switch, nothing was done yet, and the login can
    /// still be replaced.
    private var loginLock: HotspotLoginLock? {
        switch phase {
        case .looking, .preparing, .joining, .connected, .confirmed, .closing, .restoring: return .switching
        case .idle where !canOffer: return .switching // about to begin
        case .idle, .enteringLogin, .confirming, .refused, .finished: break
        }
        return downloads?.isTransferring == true ? .transferring : nil
    }

    /// Whether the switch failed in a way that a wrong name or password would explain: the
    /// hotspot was on, and the Mac did not reach the card until time was up or the user gave
    /// up. koe does not see why. Every other ending has a cause of its own.
    public var mayLoginBeWrong: Bool {
        guard case .finished(let report) = phase, let unreached else { return false }
        return (report.ending == .notJoined || report.ending == .cancelled) && login.isLoaded(for: unreached)
    }

    /// Whether `login` is that of the connected card.
    public func hasLogin(of card: CardModel) -> Bool {
        card.connectedCard.map { login.isLoaded(for: $0.serial) } ?? false
    }

    /// Whether the settings may read the login of the connected card. Not while a switch
    /// shows or needs the one of another card.
    public func canLoadLogin(of card: CardModel) -> Bool {
        guard card.connectedCard != nil, !hasLogin(of: card) else { return false }
        switch phase {
        case .idle: return canOffer
        case .finished: return true
        default: return false
        }
    }

    public func loadLogin(of card: CardModel) {
        run {
            guard self.canLoadLogin(of: card), let serial = card.connectedCard?.serial else { return }
            await self.login.load(for: serial)
        }
    }

    /// The settings have gone. A form in the window of the switch stays.
    public func leaveLogin() {
        login.conceal()
        if !isPresented { login.endEditing() }
    }

    // MARK: What the user and the transfer ask for

    /// Looks for a switch that an earlier run did not finish. Reads the network only then.
    public func load() { run { await self.readMarker() } }

    /// Makes sure that the hotspot's login is stored, and asks the user for it only if it is
    /// not. The check of the card's list is good for a short time, so nobody should have to
    /// type meanwhile: `next` begins that check. It is never called if the user cancels.
    func prepareLogin(for account: String, then next: @escaping @MainActor () -> Void) {
        guard canOffer else { return }
        isHidden = false
        offers += 1
        let number = offers
        afterLogin = (number: number, next: next)
        run {
            await self.readMarker()
            guard self.afterLogin?.number == number else { return } // cancelled
            guard self.phase == .idle, !self.isQuitting else { self.afterLogin = nil; return }
            await self.login.load(for: account)
            guard self.afterLogin?.number == number else { return }
            if self.login.state == .ready { self.goOnAfterLogin() } else { self.phase = .enteringLogin }
        }
    }

    /// The user has entered the login and goes on.
    public func useLogin() {
        guard phase == .enteringLogin, login.isUsable else { return }
        phase = .idle
        goOnAfterLogin()
    }

    /// Nobody waits for the login any more, whether it was asked for yet or not. A switch, also
    /// an earlier one that is being looked at, goes on.
    func withdrawLogin() {
        if phase == .enteringLogin { reset() } else { afterLogin = nil }
    }

    private func goOnAfterLogin() {
        let next = afterLogin?.next
        afterLogin = nil
        if !isQuitting { next?() }
    }

    /// Asks the user whether to switch. An unfinished switch has to be settled first.
    func offer(_ hotspot: any CardHotspot, account: String) {
        isHidden = false
        guard offered == nil else { hotspot.unused(); return }
        offers += 1
        let number = offers
        offered = (number: number, hotspot: hotspot)
        run {
            await self.readMarker()
            guard self.offered?.number == number else { return } // withdrawn
            guard self.phase == .idle, !self.isQuitting else { self.dropOffer(); return }
            self.phase = .looking
            // Reading the keychain again could ask the user for permission, which takes time.
            if !self.login.isReady(for: account) { await self.login.load(for: account) }
            let found = await self.cancellably {
                await self.steadyReading(reads: Self.readsToStart, within: Self.recheckLimit) { _ in true }
            }
            guard self.phase == .looking else { return } // cancelled
            if let refusal = Self.refusal(found) {
                self.phase = .refused(refusal)
            } else if let found {
                self.hotspot = hotspot
                self.account = account
                self.phase = .confirming(Self.notes(found))
            }
        }
    }

    /// The user agreed.
    public func start() {
        guard case .confirming = phase, login.isUsable, let hotspot, let account else { return }
        phase = .preparing
        run {
            guard let ending = await self.cancellably({ await self.connect(hotspot, account: account) }) else { return } // nothing was changed
            self.ending = ending
            await self.closeHotspot()
            await self.checkRestored(within: Self.returnLimit)
        }
    }

    /// The user says that the Mac has joined. Allows one check, which waits for an address
    /// that fits the card. Also repeats a check that failed. It is about the network the Mac
    /// is on now, so it ends with that network, and means nothing if there is none.
    public func checkNow() { wantsCheck = true }

    /// Stops the current step. Once the switch has begun, closing the hotspot and checking
    /// the network still follow. While restoring, only the waiting ends.
    public func cancel() {
        switch phase {
        case .enteringLogin, .confirming, .refused: reset()
        case .looking:
            stopStep()
            reset()
        case .preparing, .joining, .connected, .confirmed:
            phase = .closing
            stopStep()
        case .restoring: stopStep()
        case .idle:
            afterLogin = nil
            dropOffer()
        case .closing, .finished: break
        }
    }

    /// Looks again, without changing the network. A hotspot whose closing was not confirmed
    /// is asked to close once more.
    public func recheck() {
        guard case .finished = phase else { return }
        phase = .restoring
        markerRemains = false
        run {
            if self.isClosingUnconfirmed { await self.closeHotspot() }
            await self.checkRestored(within: Self.recheckLimit)
        }
    }

    /// The user declares the switch to be over, whatever koe could find out.
    public func finish() {
        guard case .finished = phase else { return }
        run {
            guard case .finished = self.phase, await self.clearMarker() else { return }
            self.reset()
        }
    }

    /// Whether the result can be put aside: something is left to do, or "done" cannot end it.
    /// Otherwise nobody could get to a paused batch behind the window.
    public var canPutAside: Bool {
        guard case .finished(let report) = phase else { return false }
        return report.needsAttention || markerRemains
    }

    /// Puts the result aside. The marker stays, and `show` brings the result back.
    public func later() { if case .finished = phase { isHidden = true } }
    public func show() { isHidden = false }

    /// Ends the transfer and asks the hotspot to close, without waiting for the network. A
    /// closing that was not confirmed before is asked for once more, unless a running step
    /// just did so.
    /// The marker stays, so the next start checks again.
    public func endForQuit() async {
        let wasUnconfirmed = isClosingUnconfirmed, closingsBefore = closings
        isQuitting = true
        login.clearClipboard()
        stopStep()
        await work?.value
        if offered != nil || afterLogin != nil { reset() } // still a question: nothing was changed
        if wasUnconfirmed, isClosingUnconfirmed, closings == closingsBefore { await closeHotspot() }
    }

    // MARK: Joining

    /// `nil` if nothing was changed.
    private func connect(_ hotspot: any CardHotspot, account: String) async -> SwitchEnding? {
        let reading = await steadyReading(reads: Self.readsToStart, within: Self.recheckLimit) { _ in true }
        guard !Task.isCancelled else { reset(); return nil }
        guard let reading, Self.refusal(reading) == nil else {
            phase = .refused(Self.refusal(reading) ?? .unsettled)
            return nil
        }
        before = OriginalWiFi(reading)
        do { try await marker.save(before.kind) } catch {
            try? await marker.clear()
            guard !Task.isCancelled else { reset(); return nil } // nobody waits for the reason
            phase = .refused(.notRecorded)
            return nil
        }
        isUnfinished = true
        offered = nil // from here on `close` is always called
        hotspotEnd = nil
        guard !Task.isCancelled else { return .cancelled }
        do { try await hotspot.open() } catch {
            return Task.isCancelled ? .cancelled : (error as? SwitchStopped)?.ending ?? .notOpened
        }
        guard !Task.isCancelled else { return .cancelled }
        unreached = account
        phase = .joining(.waiting)
        let failure = await waitForCard(hotspot, from: reading)
        // The password has served its purpose, or is no longer needed.
        login.clearClipboard()
        login.conceal()
        guard !Task.isCancelled else { return .cancelled }
        if let failure { return failure }
        unreached = nil
        phase = .connected
        await hotspot.use { [weak self] in
            if self?.phase == .connected { self?.phase = .confirmed }
        }
        return Task.isCancelled ? .cancelled : .done
    }

    /// Watches until the card's port can be reached, which is `nil`. Addresses only decide
    /// when to ask, and an open port does not prove that it is the card.
    ///
    /// koe asks by itself only if the Mac came from a network outside the card's range. In any
    /// other case the address may belong to the user's own network, so the user has to say so.
    /// The same holds once several checks stayed without a connection.
    private func waitForCard(_ hotspot: any CardHotspot, from original: WiFiReading) async -> SwitchEnding? {
        var needsRequest = original.place != .elsewhere || original.isInCardRange
        var last: WiFiReading?
        var equalReads = 0, readsSinceCheck = 0, unanswered = 0
        var answer: CardCheck?
        wantsCheck = false
        for _ in 0..<joinLimit {
            // Nobody can join a hotspot that is off, so its port would never be asked.
            let lost = await hotspot.lost()
            let now = await reader.wifi().wifiOnly
            guard !Task.isCancelled else { return .cancelled }
            if let lost { return lost }
            if now == last {
                equalReads += 1
            } else {
                equalReads = 1
                if !Self.mayBeSameNetwork(last, now) {
                    answer = nil
                    wantsCheck = false
                }
            }
            last = now
            readsSinceCheck += 1

            // A missing permission needs the user, who then asks for another check.
            let isDue = answer == nil || answer != .localNetworkDenied && readsSinceCheck >= Self.readsBetweenChecks
            if now.place == .cardLike, equalReads >= Self.readsToStart, wantsCheck || !needsRequest && isDue {
                wantsCheck = false
                phase = .joining(.checking)
                let reply = await hotspot.check()
                guard !Task.isCancelled else { return .cancelled }
                if reply == .reachable { return nil }
                if case .over(let ending) = reply { return ending }
                answer = reply
                readsSinceCheck = 0
                // Without the permission nobody was asked. Every other failure counts.
                if reply != .localNetworkDenied { unanswered += 1 }
                if unanswered >= Self.unansweredLimit { needsRequest = true }
            }
            phase = .joining(Self.status(now.place, answer: answer, needsRequest: needsRequest && !wantsCheck))
            await pause(.seconds(1))
        }
        return .notJoined
    }

    /// Whether the Mac may still be on the network it was on one reading before. Only the
    /// address or the gateway may have been missing then.
    private static func mayBeSameNetwork(_ last: WiFiReading?, _ now: WiFiReading) -> Bool {
        switch last?.place {
        case .noAddress: now.place == .noAddress || now.place == .cardLike
        case .cardLike: now.place == .cardLike && now.address == last?.address
        default: false
        }
    }

    private static func status(_ place: WiFiPlace, answer: CardCheck?, needsRequest: Bool) -> JoinStatus {
        switch place {
        case .off: return .wifiOff
        case .noAddress: return .noAddress
        case .unreadable, .noAdapter, .severalAdapters: return .cannotTell
        case .notJoined, .elsewhere: return .waiting
        case .cardLike: break
        }
        switch answer {
        case .refused: return .refused
        case .timedOut: return .timedOut
        case .notOverWiFi: return .notOverWiFi
        case .unreachable: return .unreachable
        case .localNetworkDenied: return .localNetworkDenied
        case .reachable, .over, nil: return needsRequest ? .similarRange : .checking
        }
    }

    private static func refusal(_ reading: WiFiReading?) -> SwitchRefusal? {
        switch reading?.place {
        case .noAdapter: .noAdapter
        case .severalAdapters: .severalAdapters
        case .unreadable, .noAddress, nil: .unsettled
        case .off, .notJoined, .cardLike, .elsewhere: nil
        }
    }

    private static func notes(_ reading: WiFiReading) -> [SwitchNote] {
        SwitchNote.allCases.filter { note in
            switch note {
            case .wifiOff: reading.place == .off
            case .otherNetwork: reading.hasOtherNetwork
            case .vpn: reading.hasVPN
            case .similarRange: reading.isInCardRange
            }
        }
    }

    // MARK: Returning

    private func closeHotspot() async {
        guard let hotspot else { return }
        phase = .closing
        let closure = await hotspot.close()
        // Noted before the connection ends, which takes time: the user may quit meanwhile.
        hotspotEnd = HotspotEnd(closure)
        await hotspot.closed(closure)
        closings += 1
    }

    /// Only watches. What the system or the user does in the meantime is reported as it is.
    private func checkRestored(within limit: Int) async {
        guard !isQuitting else { return }
        phase = .restoring
        let before = before
        let found = await cancellably {
            await self.steadyReading(reads: Self.readsToFinish, within: limit) { SwitchJudgement(before, now: $0).isFinal }
        }
        guard !isQuitting else { return }
        let judgement = found.map { SwitchJudgement(before, now: $0) }
        let left = judgement?.left ?? .unknown, original = judgement?.original ?? .unknown
        var internet = InternetAnswer.unknown // on the card's hotspot the system's view means nothing
        if left == .yes { internet = await reader.systemReportsNetwork() ? .reported : .unavailable }
        let report = SwitchReport(ending: ending, hotspot: hotspotEnd, left: left, original: original, internet: internet)
        // The network alone is not enough: the card's hotspot may still be open.
        if original == .confirmed, !report.needsAttention { _ = await clearMarker() }
        phase = .finished(report)
        isCancelWanted = false // came too late for this check, and must not stop the next one
    }

    /// Reads once a second. Returns the first reading that came `reads` times in a row and is
    /// accepted; when the time is over, the last one that lasted, or `nil` if none did.
    private func steadyReading(reads: Int, within limit: Int, until isAccepted: (WiFiReading) -> Bool) async -> WiFiReading? {
        var last: WiFiReading?
        var equalReads = 0
        for second in 1...(limit + reads) {
            let now = await reader.wifi()
            guard !Task.isCancelled else { return nil }
            equalReads = now == last ? equalReads + 1 : 1
            last = now
            let isSteady = equalReads >= reads
            if isSteady, second >= limit || isAccepted(now) { return now }
            if second >= limit, equalReads == 1 { return nil } // changed again: no conclusion in time
            await pause(.seconds(1))
        }
        return nil
    }

    // MARK: The marker and the chain of steps

    private func readMarker() async {
        guard !hasReadMarker else { return }
        hasReadMarker = true
        guard let kind = await marker.read() else { return }
        isUnfinished = true
        before = OriginalWiFi(kind: kind)
        ending = .lastTime
        await checkRestored(within: Self.recheckLimit)
    }

    private func clearMarker() async -> Bool {
        do {
            try await marker.clear()
            isUnfinished = false
            markerRemains = false
        } catch {
            markerRemains = true
            failedClearings += 1
        }
        return !markerRemains
    }

    private func reset() {
        phase = .idle
        afterLogin = nil
        dropOffer()
        hotspot = nil
        account = nil
        unreached = nil
        hotspotEnd = nil
        isHidden = false
        login.clearClipboard()
        login.conceal()
        login.endEditing()
    }

    private func dropOffer() {
        let unused = offered?.hotspot
        offered = nil
        unused?.unused()
    }

    private func run(_ step: @escaping @MainActor () async -> Void) {
        let previous = work
        work = Task {
            await previous?.value
            await step()
        }
    }

    private func cancellably<Value: Sendable>(_ step: @escaping @MainActor () async -> Value) async -> Value {
        let task = Task { await step() }
        cancelStep = { task.cancel() }
        if isCancelWanted { task.cancel() }
        let value = await task.value
        cancelStep = nil
        isCancelWanted = false
        return value
    }

    private func stopStep() {
        isCancelWanted = true
        cancelStep?()
    }

    /// Waits until the steps asked for so far have ended.
    func settle() async { await work?.value }
}
