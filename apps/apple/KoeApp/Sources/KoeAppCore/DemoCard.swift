#if DEBUG
import Foundation
import KoeSession
import KoeTransport

/// A simulated card that answers the real authentication exchange. It is used by
/// tests and the demo mode, and never touches Bluetooth.
struct DemoCard: Sendable, Concealed {
    let advertisement: BluetoothAdvertisement
    let serial: String
    let key: Data
    let transport: Data
    var recordings = DemoRecordings()

    init(id: UUID = UUID(), name: String, prefix: UInt8, serial: String, key: String, transport: String, firmware: [UInt8] = [2, 5]) {
        advertisement = BluetoothAdvertisement(id: id, name: name, companyID: 0x544a,
            manufacturerData: Data(repeating: prefix, count: 6) + Data([0, 0, 0]) + Data(firmware))
        self.serial = serial
        self.key = Self.bytes(key)
        self.transport = Self.bytes(transport)
    }

    var nearby: NearbyCard {
        NearbyCard(AdvertisedCard(id: advertisement.id, name: advertisement.name, companyID: advertisement.companyID,
                                  manufacturerData: advertisement.manufacturerData))
    }

    private static func bytes(_ hex: String) -> Data {
        let digits = hex.compactMap { $0.hexDigitValue }
        return Data(stride(from: 0, to: digits.count - 1, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
    }
}

struct DemoRadioBehavior: Sendable {
    var cards: [DemoCard]
    var availability = BluetoothAvailability.available
    var scanFailure: BluetoothFailure?
    var connectFailure: ConnectionIssue?
    var transfer = DemoTransfer.whole
    var hotspot = DemoHotspotAnswer.works
    var delay = Duration.zero
}

/// How the card sends a file.
enum DemoTransfer: Sendable {
    case whole
    /// Sends this many bytes and then nothing more.
    case stalls(after: Int)
    /// Sends this many bytes and then loses the connection.
    case breaks(after: Int)
    /// Every byte arrives, but the content is not valid audio.
    case damaged
}

/// What the card does when its hotspot is switched.
enum DemoHotspotAnswer: Sendable {
    case works
    /// Confirms the opening and turns it off again at once.
    case offAgain
    /// Opens, and later refuses to close.
    case staysOn
}

enum DemoRequest: Equatable, Sendable {
    /// One of the several requests that reading a list takes.
    case list
    case file(String)
    /// The hotspot is switched on or off.
    case hotspot(Bool)

    var file: String? {
        if case .file(let name) = self { return name }
        return nil
    }
}

actor DemoRadio: BluetoothRadio {
    private var behavior: DemoRadioBehavior
    private var links: [DemoLink] = []
    /// Everything the card was asked for after connecting, in order.
    private(set) var requests: [DemoRequest] = []
    private var heldRequest: (@Sendable (DemoRequest) -> Bool)?
    private var held: (link: UUID, answer: CheckedContinuation<Void, Never>)?
    private var holdsClosing = false
    private var closings: [CheckedContinuation<Void, Never>] = []
    private var changeBefore: (@Sendable (DemoRequest, inout DemoRadioBehavior) -> Void)?
    private(set) var scans = 0
    private(set) var attempts = 0
    var connections: Int { links.count }
    private(set) var isHotspotOn = false
    fileprivate func turnHotspot(on isOn: Bool) { isHotspotOn = isOn }

    init(cards: [DemoCard], delay: Duration = .zero) { behavior = DemoRadioBehavior(cards: cards, delay: delay) }

    func update(_ change: @Sendable (inout DemoRadioBehavior) -> Void) { change(&behavior) }

    var openLinks: Int {
        get async {
            var count = 0
            for link in links { if await link.isOpen { count += 1 } }
            return count
        }
    }

    /// The card goes away without being asked to.
    func dropLinks(_ reason: BluetoothNotice = .disconnected) async { for link in links { await link.drop(reason) } }

    /// The card turns its hotspot off without being asked to, and says so.
    func endHotspot() async {
        isHotspotOn = false
        for link in links { await link.hotspotEnded() }
    }

    /// The files asked for, in order.
    var files: [String] { requests.compactMap(\.file) }

    /// The next matching request gets no answer until `release`, or until its connection ends.
    func hold(_ matches: @escaping @Sendable (DemoRequest) -> Bool) { heldRequest = matches }
    var isHolding: Bool { held != nil }
    func release() {
        held?.answer.resume()
        held = nil
        holdsClosing = false
        for closing in closings { closing.resume() }
        closings = []
    }
    /// From now on connections take until `release` to end.
    func holdClosing() { holdsClosing = true }
    var isHoldingAClosing: Bool { !closings.isEmpty }
    fileprivate func closed(_ link: UUID) async {
        if let held, held.link == link {
            held.answer.resume()
            self.held = nil
        }
        if holdsClosing { await withCheckedContinuation { closings.append($0) } }
    }

    /// Runs before each request is answered, also by this answer.
    func onRequest(_ change: (@Sendable (DemoRequest, inout DemoRadioBehavior) -> Void)?) { changeBefore = change }

    /// Returns how the card is at the time of its answer.
    fileprivate func receive(_ request: DemoRequest, on link: UUID) async -> DemoRadioBehavior {
        requests.append(request)
        changeBefore?(request, &behavior)
        if held == nil, heldRequest?(request) == true {
            heldRequest = nil
            await withCheckedContinuation { held = (link: link, answer: $0) }
        }
        return behavior
    }

    func availability() -> BluetoothAvailability { behavior.availability }
    func waitForAuthorization() -> BluetoothAvailability { behavior.availability }

    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        scans += 1
        if let failure = behavior.scanFailure { throw failure }
        report(.started(generation))
        for card in behavior.cards { report(.discovered(generation, card.advertisement)) }
        try await Task.sleep(for: behavior.delay)
    }

    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        attempts += 1
        try await Task.sleep(for: behavior.delay)
        if let failure = behavior.connectFailure { throw failure }
        guard let card = behavior.cards.first(where: { $0.advertisement.id == id }) else { throw BluetoothFailure.unavailable }
        let link = DemoLink(generation: generation, card: card, number: links.count, radio: self)
        links.append(link)
        return link
    }
}

private actor DemoLink: BluetoothConnection, HotspotLink {
    nonisolated let generation: UUID
    private let card: DemoCard
    private let number: Int
    private let nonce = Data(1...12)
    private var reply: Data?
    private let notice = AsyncStream<BluetoothNotice>.makeStream()
    private weak var radio: DemoRadio?
    private var sending: AsyncThrowingStream<BluetoothDownloadEvent, any Error>.Continuation?
    private let hotspot = AsyncThrowingStream<HotspotReply, any Error>.makeStream()
    private(set) var isOpen = true

    init(generation: UUID, card: DemoCard, number: Int, radio: DemoRadio) {
        self.generation = generation
        self.card = card
        self.number = number
        self.radio = radio
    }

    func writeAuthentication(_ bytes: Data) throws -> SendOutcome {
        let request = try SessionBlockCipher.decrypt(bytes, key: card.transport)
        switch request[request.startIndex] {
        case 0x01: reply = padded(Data([0x81]) + (card.advertisement.manufacturerData ?? Data()))
        case 0x02: reply = padded(Data([0x82]) + Data(card.serial.utf8))
        case 0x42: reply = padded(Data([0xc2, 1, 0]) + nonce)
        case 0x43:
            let proof = try SessionAuthenticationMessages.proof(nonce: nonce, deviceKey: card.key, transaction: 1)
            let answer: [UInt8] = proof == Data(request.dropFirst(2).prefix(12)) ? [0xc3, 1, 0, 1] : [0xc3, 1, 7]
            reply = padded(Data(answer))
        default: reply = nil // not readable with this transport configuration
        }
        return .sent
    }

    func readAuthentication() throws -> BluetoothPacket {
        guard let reply else { throw ConnectionIssue.authenticationTimeout } // without the real wait
        self.reply = nil
        return BluetoothPacket(generation: generation, bytes: try SessionBlockCipher.encrypt(reply, key: card.transport))
    }

    private func receive(_ request: DemoRequest) async throws -> (recordings: DemoRecordings, transfer: DemoTransfer, hotspot: DemoHotspotAnswer) {
        let now = await radio?.receive(request, on: generation)
        guard isOpen else { throw BluetoothFailure.disconnected }
        let current = now?.cards.first { $0.advertisement.id == card.advertisement.id } ?? card
        return (recordings: current.recordings, transfer: now?.transfer ?? .whole, hotspot: now?.hotspot ?? .works)
    }

    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        let (recordings, transfer, _) = try await receive(.file(request.originalName))
        let events = AsyncThrowingStream<BluetoothDownloadEvent, any Error>.makeStream()
        func send(_ bytes: Data) { events.continuation.yield(.packet(generation: generation, attempt: request.attempt, bytes: bytes)) }
        sending = events.continuation
        let size = Int(request.byteCount)
        let content = transfer.isDamaged ? Data(count: size) : recordings.files[request.originalName] ?? Data(count: size)
        switch transfer {
        case .whole, .damaged:
            for packet in try DemoRecordings.packets(content) { send(packet) }
            events.continuation.yield(.windowEnded(generation: generation, attempt: request.attempt))
            events.continuation.finish()
        case .stalls(let count), .breaks(let count):
            for packet in try DemoRecordings.packets(content, upTo: count) { send(packet) }
            if case .breaks = transfer { drop(.disconnected) }
        }
        return BluetoothDownloadStart(outcome: .sent, events: events.stream)
    }

    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        let recordings = try await receive(.list).recordings
        return [try recordings.reply(command: command, body: body, connection: number)]
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }

    func hotspotLink() -> any HotspotLink { self }
    func replies() -> AsyncThrowingStream<HotspotReply, any Error> { hotspot.stream }
    func write(command: UInt16, body: Data, submission: UUID) async throws -> SendOutcome {
        try HotspotCommandPolicy.validate(command: command, body: body)
        guard command == HotspotCommandPolicy.command else { return .sent }
        let wanted = body == Data([1])
        let answer = try await receive(.hotspot(wanted)).hotspot
        let isOn = wanted || answer == .staysOn
        await radio?.turnHotspot(on: isOn && answer != .offAgain)
        hotspot.continuation.yield(HotspotReply(submission: submission, isOn: isOn))
        if wanted, answer == .offAgain { hotspot.continuation.yield(HotspotReply(submission: submission, isOn: false)) }
        return .sent
    }

    func hotspotEnded() { hotspot.continuation.yield(HotspotReply(submission: UUID(), isOn: false)) }

    func close() async {
        isOpen = false
        notice.continuation.finish()
        hotspot.continuation.finish()
        sending?.finish(throwing: BluetoothFailure.disconnected)
        await radio?.closed(generation)
    }

    func drop(_ reason: BluetoothNotice) {
        isOpen = false
        notice.continuation.yield(reason)
        hotspot.continuation.finish(throwing: BluetoothFailure.disconnected)
        sending?.finish(throwing: BluetoothFailure.disconnected)
    }

    private func padded(_ data: Data) -> Data { data + Data(count: 16 - data.count) }
}

private extension DemoTransfer {
    var isDamaged: Bool { if case .damaged = self { true } else { false } }
}

/// The card page in each state: `--demo=connect --card=NAME`. NAME is `import`, `idle`,
/// `scanning`, `found`, `key`, `connecting`, `connected`, `notsaved` or a `CardProblem`.
enum DemoCards {
    /// Key and transport configuration of the simulated card.
    static let sampleSecret = String(repeating: "0", count: 32)
    static let connected = ConnectedCard(name: "Get-Demo", firmware: "0.2.5", serial: "DEMO-CARD")

    @MainActor static func model(arguments: [String], copies: (any CardCopySource)?) -> CardModel? {
        guard arguments.contains(where: { $0 == "--demo" || $0.hasPrefix("--demo=") }) else { return nil }
        let option = "--card="
        let name = arguments.first { $0.hasPrefix(option) }.map { String($0.dropFirst(option.count)) } ?? "idle"
        let list = DemoLists.name(arguments)
        var card = DemoCard(name: connected.name, prefix: 0xd0, serial: connected.serial, key: sampleSecret, transport: sampleSecret)
        card.recordings = DemoLists.recordings(list)
        // KoeKit connects again for every five recordings.
        let radio = DemoRadio(cards: [card], delay: list == "many" ? .zero : .milliseconds(600))
        let model = CardModel(radio: radio, store: store(name, card), library: copies, isDemo: true,
                              phase: phase(name), cards: ["import", "idle", "scanning"].contains(name) ? [] : [card.nearby],
                              isDownloading: name == "connected" && DemoDownloads.isRunning(arguments))
        if name == "connected" { model.list.begin(with: DemoListReader(card: card, neverAnswers: list == "loading")) }
        return model
    }

    private static func phase(_ name: String) -> CardPhase {
        switch name {
        case "scanning": .scanning
        case "found": .choosing
        case "key", "notsaved": .enteringKey
        case "connecting": .connecting
        case "connected": .connected(connected)
        default: CardProblem(rawValue: name).map(CardPhase.problem) ?? .idle
        }
    }

    private static func store(_ name: String, _ card: DemoCard) -> MemoryCredentialStore {
        var values: [CredentialKind: [String: CredentialValue]] = [:]
        if let secret = CardSecret(sampleSecret), name != "import" {
            values[.transport] = [CardVault.transportAccount: CardVault.value(secret)]
            if !["key", "notsaved"].contains(name), let marker = card.nearby.marker {
                let saved = SavedCard(serial: card.serial, name: connected.name, marker: marker)
                values[.cardKey] = (try? CardVault.value(CardRecord(card: saved, key: secret))).map { [card.serial: $0] }
            }
        }
        return MemoryCredentialStore(values, failsReads: name == CardProblem.keychainUnreadable.rawValue, failsWrites: name == "notsaved")
    }
}
#endif
