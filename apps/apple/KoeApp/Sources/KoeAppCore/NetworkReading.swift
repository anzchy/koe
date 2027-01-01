import Foundation

struct IPv4: Hashable, Sendable {
    let raw: UInt32

    init(raw: UInt32) { self.raw = raw }

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4 else { return nil }
        var raw: UInt32 = 0
        for part in parts {
            guard let part else { return nil }
            raw = raw << 8 | UInt32(part)
        }
        self.raw = raw
    }

    /// Assigned by the Mac itself when nobody gave it an address.
    var isLinkLocal: Bool { raw >> 16 == 0xa9fe }
}

/// The fixed range of the card's hotspot, from docs/research/getseed-2.5.1原理说明.md §7.1.
/// Many home networks use the same one, so it never proves that the Mac is on a card.
enum CardRange {
    static let address = "192.168.0.1"
    static let gateway = IPv4(raw: 0xc0a8_0001)
    static func contains(_ address: IPv4) -> Bool { address.raw >> 8 == gateway.raw >> 8 }
}

enum WiFiPlace: Equatable, Sendable {
    case noAdapter
    /// More than one Wi-Fi adapter is on, and nothing says which one the user means.
    case severalAdapters
    case off, notJoined, noAddress, cardLike, elsewhere
}

/// What the Wi-Fi adapter shows, without the network's name: reading that would need the
/// location permission. Kept in memory only, and never printed.
struct WiFiReading: Equatable, Sendable, Concealed {
    enum Radio: Sendable { case missing, several, off, on }

    var radio: Radio
    var isJoined = false
    var address: IPv4?
    var mask: IPv4?
    var gateways: Set<IPv4> = []
    /// Another connection, such as Ethernet, has an address.
    var hasOtherNetwork = false
    /// A tunnel has an address. One that only uses IPv6 is not noticed.
    var hasVPN = false

    var place: WiFiPlace {
        switch radio {
        case .missing: return .noAdapter
        case .several: return .severalAdapters
        case .off: return .off
        case .on: break
        }
        guard isJoined else { return .notJoined }
        guard let address, !address.isLinkLocal else { return .noAddress }
        guard CardRange.contains(address) else { return .elsewhere }
        // The hotspot may name no gateway. Only another gateway rules the card out.
        return gateways.isEmpty || gateways.contains(CardRange.gateway) ? .cardLike : .elsewhere
    }

    /// Whether both have the same range and gateway. That is no proof of the same network.
    func resembles(_ other: WiFiReading) -> Bool {
        guard let address, let mask, let otherAddress = other.address, let otherMask = other.mask else { return false }
        return mask == otherMask && address.raw & mask.raw == otherAddress.raw & mask.raw && gateways == other.gateways
    }

    /// Whether the Mac has certainly moved since `other` was read.
    func hasMoved(since other: WiFiReading) -> Bool {
        radio != other.radio || isJoined != other.isJoined || address != other.address
    }
}

/// Reads the state of this Mac. Nothing here can change it.
protocol NetworkReader: Sendable {
    func wifi() async -> WiFiReading
    /// What macOS itself says about having a usable network. Nothing is sent anywhere.
    func systemReportsNetwork() async -> Bool
}

// MARK: Before and after

/// The kind of state before the switch. Saved in the marker, so it says nothing else.
enum OriginalKind: String, Codable, Sendable {
    case off, notJoined, joined
    /// The marker could not be read.
    case unclear
}

/// The state to return to. The reading is missing after a restart.
struct OriginalWiFi: Sendable, Concealed {
    let kind: OriginalKind
    let reading: WiFiReading?

    init(kind: OriginalKind) {
        self.kind = kind
        reading = nil
    }

    init(_ reading: WiFiReading) {
        self.reading = reading
        switch reading.place {
        case .off: kind = .off
        case .notJoined: kind = .notJoined
        case .cardLike, .elsewhere: kind = .joined
        case .noAdapter, .severalAdapters, .noAddress: kind = .unclear
        }
    }

    /// Whether this network may look just like the card's hotspot.
    fileprivate var mayLookLikeCard: Bool {
        switch kind {
        case .off, .notJoined: false
        case .joined: reading.map { $0.place == .cardLike } ?? true
        case .unclear: true
        }
    }
}

public enum SwitchAnswer: Sendable { case yes, no, unknown }

public enum OriginalNetwork: CaseIterable, Sendable {
    /// Only for Wi-Fi that was off or not joined. A network cannot be confirmed without its name.
    case confirmed
    /// Same range and gateway as before.
    case likely
    case different, stillOnCard, notConnected, wifiOff, wifiStillOn, unknown
}

/// Two separate conclusions from one reading. Neither is derived from the other.
struct SwitchJudgement: Equatable, Sendable {
    let left: SwitchAnswer
    let original: OriginalNetwork
    /// Whether waiting longer would not change the conclusion.
    let isFinal: Bool

    init(_ before: OriginalWiFi, now: WiFiReading) {
        let place = now.place
        left = Self.left(before, place)
        original = Self.original(before, now, place)
        switch original {
        case .confirmed, .likely: isFinal = true
        case .wifiStillOn: isFinal = left == .yes // koe does not turn it off
        case .unknown: isFinal = place != .noAddress
        case .different, .stillOnCard, .notConnected, .wifiOff: isFinal = false
        }
    }

    private static func left(_ before: OriginalWiFi, _ place: WiFiPlace) -> SwitchAnswer {
        switch place {
        case .off, .notJoined, .elsewhere, .noAdapter: .yes
        case .noAddress, .severalAdapters: .unknown
        case .cardLike: before.mayLookLikeCard ? .unknown : .no
        }
    }

    private static func original(_ before: OriginalWiFi, _ now: WiFiReading, _ place: WiFiPlace) -> OriginalNetwork {
        if before.kind == .unclear || place == .noAdapter || place == .severalAdapters { return .unknown }
        if before.kind == .off { return place == .off ? .confirmed : .wifiStillOn }
        if place == .off { return .wifiOff }
        if before.kind == .notJoined, place == .notJoined { return .confirmed }
        if place == .notJoined || place == .noAddress { return .notConnected }
        if place == .cardLike { return before.mayLookLikeCard ? .unknown : .stillOnCard }
        if before.kind == .notJoined { return .different }
        guard let reading = before.reading else { return .unknown }
        return reading.resembles(now) ? .likely : .different
    }
}
