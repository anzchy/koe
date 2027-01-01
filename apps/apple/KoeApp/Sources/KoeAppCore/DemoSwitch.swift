#if DEBUG
import KoeTransport

/// The switch in each state: `--demo=connect --network=NAME`, with a name from `DemoSwitches`. The
/// model runs as usual, with a simulated network, card, keychain and clipboard. Nothing on
/// this Mac is read or changed.
struct DemoSwitch: Sendable {
    enum Entry: Sendable { case open, cancelled, saved }
    /// `requesting` is a transfer without a reply yet.
    enum Hold: Sendable { case looking, opening, checking, requesting, using, closing, restoring }

    var before = WiFiReading.demo("10.0.0.2", "10.0.0.1")
    /// After the hotspot opened, as if the user had acted.
    var joined = WiFiReading.demo("192.168.0.2", "192.168.0.1")
    /// After the hotspot closed. `nil` is the state from before.
    var after: WiFiReading?
    var changesConstantly = false
    var check = CardCheck.reachable
    /// The step that does not end by itself.
    var hold: Hold?
    var closure = HotspotClosure.closed
    var opens = true
    /// Why it did not open, where that is known.
    var stopped: SwitchEnding?
    var reportsNetwork = true
    var savesMarker = true
    var clearsMarker = true
    var unfinished: OriginalKind?
    var hasLogin = true
    var readsLogin = true
    var savesLogin = true
    /// What the simulated user does with the login while being asked whether to switch.
    var entry: Entry?
    /// Starts with the question for the login, as before a transfer.
    var asksLogin = false
    /// Whether the simulated user agrees, and later stops the transfer.
    var agrees = true
    var cancels = false
    /// Whether the simulated user says to have joined, where koe does not check by itself.
    var saysJoined = false
    /// By default many more readings than anyone would watch.
    var joinLimit = 1_000_000

    @MainActor func run(downloads: DownloadModel? = nil, pause: @escaping Pause) -> DemoSwitchRun {
        var values: [CredentialKind: [String: CredentialValue]] = [:]
        if hasLogin, let login = try? HotspotLogin.make(name: "Koe-Demo", phrase: DemoCards.sampleSecret).get() {
            values[.hotspot] = [DemoSwitches.account: login.stored]
        }
        let login = HotspotLoginModel(store: MemoryCredentialStore(values, failsReads: !readsLogin, failsWrites: !savesLogin),
                                      pasteboard: DemoPasteboard()) { try? await Task.sleep(for: $0) }
        let marker = MemorySwitchMarker(unfinished, failsSaving: !savesMarker, failsClearing: !clearsMarker)
        let network = DemoNetwork(self)
        let model = NetworkSwitchModel(reader: network, marker: marker, login: login, pause: pause, joinLimit: joinLimit,
                                       downloads: downloads, isDemo: true)
        return DemoSwitchRun(demo: self, model: model, network: network, pause: pause)
    }
}

/// Plays the user: starts the switch and goes as far as the demo says.
@MainActor struct DemoSwitchRun {
    let demo: DemoSwitch
    let model: NetworkSwitchModel
    fileprivate let network: DemoNetwork
    fileprivate let pause: Pause

    func begin() async {
        model.load()
        await model.settle()
        guard model.phase == .idle else { return } // an unfinished switch is shown instead
        let hotspot = DemoHotspot(demo: demo, network: network)
        if demo.asksLogin {
            model.prepareLogin(for: DemoSwitches.account) { model.offer(hotspot, account: DemoSwitches.account) }
            return
        }
        model.offer(hotspot, account: DemoSwitches.account)
        guard demo.hold != .looking else { return }
        await model.settle()
        if let entry = demo.entry { enter(entry) }
        guard demo.agrees else { return }
        model.start()
        if demo.saysJoined, await reaches({ $0 == .joining(.similarRange) }) { model.checkNow() }
        if demo.cancels, await reaches({ $0 == .confirmed }) { model.cancel() }
    }

    private func enter(_ entry: DemoSwitch.Entry) {
        model.login.edit()
        switch entry {
        case .open: break
        case .cancelled: model.login.cancelEditing()
        case .saved: _ = model.login.save(name: "Koe-Demo-2", phrase: DemoCards.sampleSecret)
        }
    }

    /// Waits for a phase. Gives up when the switch ends without it.
    private func reaches(_ isWanted: (SwitchPhase) -> Bool) async -> Bool {
        while !Task.isCancelled {
            let phase = model.phase
            if isWanted(phase) { return true }
            switch phase {
            case .idle, .enteringLogin, .confirming, .refused, .finished: return false
            case .looking, .preparing, .joining, .connected, .confirmed, .closing, .restoring: await pause(.milliseconds(100))
            }
        }
        return false
    }
}

@MainActor enum DemoSwitches {
    static let account = DemoCards.connected.serial
    private static let off = WiFiReading(radio: .off)
    private static let home = DemoSwitch().before
    private static let card = DemoSwitch().joined
    private static let office = WiFiReading.demo("10.8.0.2", "10.8.0.1")

    static let steps: [String: DemoSwitch] = [
        "looking": DemoSwitch(hold: .looking),
        "confirm": DemoSwitch(agrees: false),
        "notes": DemoSwitch(before: WiFiReading(radio: .off, hasOtherNetwork: true, hasVPN: true), agrees: false),
        "similar-confirm": DemoSwitch(before: card, agrees: false),
        "login": DemoSwitch(hasLogin: false, asksLogin: true),
        "import": DemoSwitch(hasLogin: false, agrees: false),
        "unreadable": DemoSwitch(readsLogin: false, agrees: false),
        "login-again": DemoSwitch(entry: .open, agrees: false),
        "login-kept": DemoSwitch(entry: .cancelled, agrees: false),
        "login-replaced": DemoSwitch(entry: .saved, agrees: false),
        "login-not-replaced": DemoSwitch(savesLogin: false, entry: .saved, agrees: false),
        "no-adapter": DemoSwitch(before: WiFiReading(radio: .missing)),
        "several": DemoSwitch(before: WiFiReading(radio: .several)),
        "unsettled": DemoSwitch(before: WiFiReading(radio: .on, isJoined: true)),
        "not-recorded": DemoSwitch(savesMarker: false),
        "preparing": DemoSwitch(hold: .opening),
        "joining": DemoSwitch(joined: home),
        "wifi-off": DemoSwitch(joined: off),
        "no-address": DemoSwitch(joined: WiFiReading(radio: .on, isJoined: true)),
        "similar": DemoSwitch(before: card),
        "cannot-tell": DemoSwitch(joined: WiFiReading(radio: .several)),
        "checking": DemoSwitch(hold: .checking),
        "refused": DemoSwitch(check: .refused),
        "timed-out": DemoSwitch(check: .timedOut),
        "no-wifi-route": DemoSwitch(check: .notOverWiFi),
        "denied": DemoSwitch(check: .localNetworkDenied),
        "unreachable": DemoSwitch(check: .unreachable),
        "connected": DemoSwitch(hold: .requesting),
        "card-confirmed": DemoSwitch(hold: .using),
        "closing": DemoSwitch(hold: .closing),
        "restoring": DemoSwitch(hold: .restoring)
    ]

    static let results: [String: DemoSwitch] = [
        "likely": DemoSwitch(),
        "confirmed": DemoSwitch(before: off, after: off, saysJoined: true),
        "different": DemoSwitch(after: office),
        "on-card": DemoSwitch(after: card),
        "not-connected": DemoSwitch(after: WiFiReading(radio: .on)),
        "no-ipv4": DemoSwitch(after: WiFiReading(radio: .on, isJoined: true)),
        "wifi-still-off": DemoSwitch(after: off),
        "wifi-still-on": DemoSwitch(before: off, after: home, saysJoined: true),
        "unknown": DemoSwitch(changesConstantly: true),
        "offline": DemoSwitch(reportsNetwork: false),
        "cancelled": DemoSwitch(hold: .using, cancels: true, joinLimit: 300),
        "not-opened": DemoSwitch(closure: .notOpened, opens: false),
        "expired": DemoSwitch(stopped: .expired),
        "hotspot-lost": DemoSwitch(check: .over(.hotspotLost)),
        "not-joined": DemoSwitch(joined: home, joinLimit: 3),
        "hotspot-open": DemoSwitch(closure: .stillOpen),
        "hotspot-unknown": DemoSwitch(closure: .unknown(.noReply)),
        "unfinished": DemoSwitch(unfinished: .joined),
        "not-cleared": DemoSwitch(clearsMarker: false)
    ]

    /// For the settings: nothing is stored yet, and no switch is begun.
    static let withoutLogin = "no-login"

    /// A simulated model for every demo start. Without a known name it has nothing to show.
    static func model(arguments: [String], downloads: DownloadModel? = nil) -> NetworkSwitchModel? {
        guard arguments.contains(where: { $0 == "--demo" || $0.hasPrefix("--demo=") }) else { return nil }
        let option = "--network="
        let name = arguments.first { $0.hasPrefix(option) }.map { String($0.dropFirst(option.count)) } ?? ""
        let demo = steps[name] ?? results[name]
        // Ten times as fast as in real use.
        let run = (demo ?? DemoSwitch(hasLogin: name != withoutLogin)).run(downloads: downloads) { try? await Task.sleep(for: $0 / 10) }
        if demo != nil { Task { await run.begin() } }
        return run.model
    }
}

private actor DemoNetwork: NetworkReader {
    private let demo: DemoSwitch
    private var now: WiFiReading
    private var isClosed = false
    private var reads = 0

    init(_ demo: DemoSwitch) {
        self.demo = demo
        now = demo.before
    }

    func wifi() async -> WiFiReading {
        reads += 1
        if demo.hold == .looking || demo.hold == .restoring && isClosed { await DemoHotspot.untilCancelled() }
        if demo.changesConstantly, isClosed, reads.isMultiple(of: 2) { return demo.joined }
        return now
    }

    func systemReportsNetwork() -> Bool { demo.reportsNetwork }

    func opened() { now = demo.joined }
    func closed() {
        now = demo.after ?? demo.before
        isClosed = true
    }
}

private struct DemoHotspot: CardHotspot {
    private struct Refused: Error {}
    let demo: DemoSwitch
    let network: DemoNetwork

    static func untilCancelled() async { try? await Task.sleep(for: .seconds(86_400)) }

    func open() async throws {
        if demo.hold == .opening { await Self.untilCancelled() }
        if let ending = demo.stopped { throw SwitchStopped(ending: ending) }
        guard demo.opens else { throw Refused() }
        await network.opened()
    }
    func check() async -> CardCheck {
        if demo.hold == .checking { await Self.untilCancelled() }
        return demo.check
    }
    func use(onCard: @escaping @MainActor @Sendable () -> Void) async {
        if demo.hold == .requesting { await Self.untilCancelled() }
        await onCard()
        if demo.hold == .using { await Self.untilCancelled() }
    }
    func close() async -> HotspotClosure {
        // Closing cannot be cancelled, so this ends after a while.
        if demo.hold == .closing { try? await Task.sleep(for: .seconds(60)) }
        await network.closed()
        return demo.closure
    }
}

/// Keeps the clipboard of this Mac out of the demo.
private struct DemoPasteboard: SecretPasteboard {
    func put(_ text: String) -> Int { 0 }
    func clear(ifStill count: Int) {}
}

extension WiFiReading {
    fileprivate static func demo(_ address: String, _ gateway: String) -> WiFiReading {
        WiFiReading(radio: .on, isJoined: true, address: IPv4(address), mask: IPv4("255.255.255.0"),
                    gateways: Set([IPv4(gateway)].compactMap { $0 }))
    }
}
#endif
