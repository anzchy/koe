import Foundation
import KoeTransport
@testable import KoeAppCore

// Invented addresses. No test reads or changes the network of this Mac.
extension WiFiReading {
    static func joined(_ address: String, gateway: String?, other: Bool = false, vpn: Bool = false) -> WiFiReading {
        WiFiReading(radio: .on, isJoined: true, address: IPv4(address), mask: IPv4("255.255.255.0"),
                    gateways: Set([gateway].compactMap { $0.flatMap { IPv4($0) } }), hasOtherNetwork: other, hasVPN: vpn)
    }

    static let home = joined("10.1.2.3", gateway: "10.1.2.1")
    static let office = joined("10.9.9.3", gateway: "10.9.9.1")
    static let card = joined("192.168.0.50", gateway: nil)
    /// A home network that uses the same range as the card.
    static let similarHome = joined("192.168.0.20", gateway: "192.168.0.1")
    static let off = WiFiReading(radio: .off)
    static let notJoined = WiFiReading(radio: .on)
    static let noAddress = WiFiReading(radio: .on, isJoined: true)
    static let several = WiFiReading(radio: .several)
    static let missing = WiFiReading(radio: .missing)
    static let unreadable = WiFiReading(radio: .unreadable)
}

/// Holds the code under test at one place until the test lets it go on, so no test
/// depends on real time. Cancelling the held task also lets it go on.
actor Gate {
    private var isClosed: Bool
    private var held: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []

    init(closed: Bool = false) { isClosed = closed }

    func close() { isClosed = true }

    func open() {
        isClosed = false
        let waiting = held
        held = []
        for one in waiting { one.resume() }
    }

    func pass() async {
        guard isClosed else { return }
        let watching = watchers
        watchers = []
        for one in watching { one.resume() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { held.append($0) }
        } onCancel: {
            Task { await self.open() }
        }
    }

    /// Returns once something is being held. If nothing ever arrives, the time limit of
    /// the suite cancels the test, and this ends as well instead of hanging the run.
    func arrival() async {
        guard held.isEmpty else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { watcher in
                if Task.isCancelled { watcher.resume() } else { watchers.append(watcher) }
            }
        } onCancel: {
            Task { await self.stopWatching() }
        }
    }

    private func stopWatching() {
        let watching = watchers
        watchers = []
        for one in watching { one.resume() }
    }
}

/// The Wi-Fi state as the test sets it.
actor StubNetwork: NetworkReader {
    private var now: WiFiReading
    private var coming: [WiFiReading] = []
    private var flips: [WiFiReading] = []
    private var reportsNetwork = true
    private(set) var reads = 0
    private(set) var pathQuestions = 0
    /// Holds the question what macOS says about the network.
    let question = Gate()

    init(_ now: WiFiReading) { self.now = now }

    /// Shows each of `passing` once, then stays at `reading`.
    func show(_ reading: WiFiReading, after passing: [WiFiReading] = []) {
        now = reading
        coming = passing
        flips = []
    }
    /// Never settles.
    func alternate(_ readings: [WiFiReading]) { flips = readings }
    func report(network: Bool) { reportsNetwork = network }

    func wifi() -> WiFiReading {
        reads += 1
        if !flips.isEmpty { return flips[reads % flips.count] }
        return coming.isEmpty ? now : coming.removeFirst()
    }

    func systemReportsNetwork() async -> Bool {
        pathQuestions += 1
        await question.pass()
        return reportsNetwork
    }
}

/// The card's hotspot and the transfer. The user "joins" when it opens and the system
/// "returns" when it closes, unless the test says otherwise.
actor StubHotspot: CardHotspot {
    enum Event: Equatable { case open, check, use, close }
    struct Refused: Error {}

    private let network: StubNetwork
    private let marker: MemorySwitchMarker
    private var joined: WiFiReading?
    private var returned: WiFiReading?
    private var answers: [CardCheck]
    private var closures: [HotspotClosure]
    private let refusal: (any Error)?
    nonisolated let canClose: Bool
    private(set) var events: [Event] = []
    /// What the marker said when the hotspot was about to open.
    private(set) var markerAtOpening: OriginalKind?
    let gates: [Gate]

    /// The last of `answers` and `closures` is repeated.
    init(_ network: StubNetwork, marker: MemorySwitchMarker, joined: WiFiReading? = .card, returned: WiFiReading? = .home,
         answers: [CardCheck] = [.reachable], closures: [HotspotClosure] = [.closed], refusal: (any Error)? = nil,
         canClose: Bool = true, gates: [Gate]) {
        self.network = network
        self.marker = marker
        self.joined = joined
        self.returned = returned
        self.answers = answers
        self.closures = closures
        self.refusal = refusal
        self.canClose = canClose
        self.gates = gates
    }

    nonisolated func gate(_ event: Event) -> Gate {
        switch event {
        case .open: gates[0]
        case .check: gates[1]
        case .use: gates[2]
        case .close: gates[3]
        }
    }
    /// Before the first reply that shows the card.
    nonisolated var reply: Gate { gates[4] }
    /// While the connection ends, after the closing was answered.
    nonisolated var ending: Gate { gates[5] }

    func count(_ event: Event) -> Int { events.filter { $0 == event }.count }
    func returns(to reading: WiFiReading?) { returned = reading }

    func open() async throws {
        events.append(.open)
        markerAtOpening = await marker.read()
        await gate(.open).pass()
        if let refusal { throw refusal }
        if let joined { await network.show(joined) }
    }

    func check() async -> CardCheck {
        events.append(.check)
        await gate(.check).pass()
        return answers.count > 1 ? answers.removeFirst() : answers[0]
    }

    func use(onCard: @escaping @MainActor @Sendable () -> Void) async {
        events.append(.use)
        await reply.pass()
        await onCard()
        await gate(.use).pass()
    }

    func close() async -> HotspotClosure {
        events.append(.close)
        await gate(.close).pass()
        if let returned { await network.show(returned) }
        return closures.count > 1 ? closures.removeFirst() : closures[0]
    }

    func closed(_ closure: HotspotClosure) async { await ending.pass() }
}

/// A transfer whose first reply comes after it was cancelled.
struct LateHotspot: CardHotspot {
    let network: StubNetwork
    let beforeReply = DownloadGate(), afterReply = DownloadGate()
    init(_ network: StubNetwork) { self.network = network }

    func open() async throws { await network.show(.card) }
    func check() async -> CardCheck { .reachable }
    func use(onCard: @escaping @MainActor @Sendable () -> Void) async {
        await beforeReply.pass()
        await onCard()
        await afterReply.pass()
    }
    func close() async -> HotspotClosure {
        await network.show(.home)
        return .closed
    }
}

/// Counts how often it is told that it will not be used.
@MainActor final class UnusedHotspot: CardHotspot {
    private(set) var count = 0
    func open() async throws {}
    func check() async -> CardCheck { .unreachable }
    func use(onCard: @escaping @MainActor @Sendable () -> Void) async {}
    func close() async -> HotspotClosure { .notOpened }
    func unused() { count += 1 }
}

/// Remembers what was copied, without the clipboard of this Mac.
@MainActor final class StubPasteboard: SecretPasteboard {
    private(set) var text: String?
    private var count = 0

    func put(_ text: String) -> Int {
        self.text = text
        count += 1
        return count
    }
    func clear(ifStill count: Int) { if count == self.count { text = nil } }
    /// The user copies something else.
    func replace(with text: String) { _ = put(text) }
}

enum SyntheticHotspot {
    static let account = "SYNTHETIC-01"
    static let name = "Synthetic-Hotspot"
    static let phrase = "synthetic phrase"
    static let newName = "Synthetic-Hotspot-2"
    static let newPhrase = "synthetic phrase 2"
}

@MainActor struct SwitchFixture {
    let network: StubNetwork
    let marker: MemorySwitchMarker
    let pasteboard = StubPasteboard()
    /// Every wait of the model stops here while this is closed.
    let ticks = Gate()
    /// For the steps of the hotspot: open, check, use and close, for the first reply, and for
    /// the end of the connection.
    private let steps = [Gate(), Gate(), Gate(), Gate(), Gate(), Gate()]
    let store: MemoryCredentialStore
    let model: NetworkSwitchModel

    init(_ now: WiFiReading = .home, marker: MemorySwitchMarker = MemorySwitchMarker(), hasLogin: Bool = true, joinLimit: Int = 300) {
        network = StubNetwork(now)
        self.marker = marker
        var values: [CredentialKind: [String: CredentialValue]] = [:]
        if hasLogin, case .success(let login) = HotspotLogin.make(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase) {
            values[.hotspot] = [SyntheticHotspot.account: login.stored]
        }
        store = MemoryCredentialStore(values)
        let ticks = ticks
        let pause: Pause = { _ in await ticks.pass() }
        // The clipboard waits for real here, so only its own tests see it run out.
        let login = HotspotLoginModel(store: store, pasteboard: pasteboard) { try? await Task.sleep(for: $0) }
        model = NetworkSwitchModel(reader: network, marker: marker, login: login, pause: pause, joinLimit: joinLimit)
    }

    func hotspot(joined: WiFiReading? = .card, returned: WiFiReading? = .home, answers: [CardCheck] = [.reachable],
                 closures: [HotspotClosure] = [.closed], refusal: (any Error)? = nil, canClose: Bool = true) -> StubHotspot {
        StubHotspot(network, marker: marker, joined: joined, returned: returned, answers: answers, closures: closures,
                    refusal: refusal, canClose: canClose, gates: steps)
    }

    /// Waits until the steps asked for so far have ended. To be used instead of waiting for
    /// the model itself, whose steps are held at gates.
    func settle() async { await openingGatesIfCancelled { await model.settle() } }
    func endForQuit() async { await openingGatesIfCancelled { await model.endForQuit() } }

    /// The time limit of the suite cancels only the test. The steps of the model run in tasks
    /// of their own, so if the model fails to cancel them, they would be held for ever.
    private func openingGatesIfCancelled(_ wait: @MainActor () async -> Void) async {
        let gates = steps + [ticks, network.question]
        await withTaskCancellationHandler {
            await wait()
        } onCancel: {
            Task { for gate in gates { await gate.open() } }
        }
    }

    /// Up to the question whether to switch.
    func offer(_ hotspot: StubHotspot) async {
        model.offer(hotspot, account: SyntheticHotspot.account)
        await settle()
    }

    /// Up to the first reading while the user is asked to join. The next wait is held until
    /// `ticks` opens.
    func join(_ hotspot: StubHotspot) async {
        await hotspot.gate(.open).close()
        await offer(hotspot)
        model.start()
        await hotspot.gate(.open).arrival()
        await ticks.close()
        await hotspot.gate(.open).open()
        await ticks.arrival()
    }

    /// The whole way, without stopping.
    func run(_ hotspot: StubHotspot) async {
        await offer(hotspot)
        model.start()
        await settle()
    }

    var report: SwitchReport? {
        if case .finished(let report) = model.phase { report } else { nil }
    }
}
