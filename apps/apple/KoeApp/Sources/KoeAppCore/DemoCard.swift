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
    var delay = Duration.zero
}

actor DemoRadio: BluetoothRadio {
    private var behavior: DemoRadioBehavior
    private var links: [DemoLink] = []
    private(set) var scans = 0
    private(set) var attempts = 0
    var connections: Int { links.count }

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
        let link = DemoLink(generation: generation, card: card, number: links.count)
        links.append(link)
        return link
    }
}

private actor DemoLink: BluetoothConnection {
    nonisolated let generation: UUID
    private let card: DemoCard
    private let number: Int
    private let nonce = Data(1...12)
    private var reply: Data?
    private let notice = AsyncStream<BluetoothNotice>.makeStream()
    private(set) var isOpen = true

    init(generation: UUID, card: DemoCard, number: Int) {
        self.generation = generation
        self.card = card
        self.number = number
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

    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        return [try card.recordings.reply(command: command, body: body, connection: number)]
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }

    func close() {
        isOpen = false
        notice.continuation.finish()
    }

    func drop(_ reason: BluetoothNotice) {
        isOpen = false
        notice.continuation.yield(reason)
    }

    private func padded(_ data: Data) -> Data { data + Data(count: 16 - data.count) }
}

/// The card page in each state: `--demo=connect --card=NAME`. NAME is `import`, `idle`,
/// `scanning`, `found`, `key`, `connecting`, `connected`, `notsaved` or a `CardProblem`.
enum DemoCards {
    /// Key and transport configuration of the simulated card.
    static let sampleSecret = String(repeating: "0", count: 32)
    static let connected = ConnectedCard(name: "Get-Demo", firmware: "0.2.5")

    @MainActor static func model(arguments: [String], copies: (any CardCopySource)?) -> CardModel? {
        guard arguments.contains(where: { $0 == "--demo" || $0.hasPrefix("--demo=") }) else { return nil }
        let option = "--card="
        let name = arguments.first { $0.hasPrefix(option) }.map { String($0.dropFirst(option.count)) } ?? "idle"
        let list = DemoLists.name(arguments)
        var card = DemoCard(name: connected.name, prefix: 0xd0, serial: "DEMO-CARD", key: sampleSecret, transport: sampleSecret)
        card.recordings = DemoLists.recordings(list)
        // KoeKit connects again for every five recordings.
        let radio = DemoRadio(cards: [card], delay: list == "many" ? .zero : .milliseconds(600))
        let model = CardModel(radio: radio, store: store(name, card), library: copies, isDemo: true,
                              phase: phase(name), cards: ["import", "idle", "scanning"].contains(name) ? [] : [card.nearby])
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
