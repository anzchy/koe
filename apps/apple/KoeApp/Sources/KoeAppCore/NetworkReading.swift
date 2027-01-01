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
    /// Reading failed. Not the same as finding nothing.
    case unreadable
    case noAdapter
    /// More than one Wi-Fi adapter is on, and nothing says which one the user means.
    case severalAdapters
    case off, notJoined, noAddress, cardLike, elsewhere
}

/// What the Wi-Fi adapter shows, without the network's name: reading that would need the
/// location permission. Kept in memory only, and never printed.
struct WiFiReading: Equatable, Sendable, Concealed {
    enum Radio: Sendable { case unreadable, missing, several, off, on }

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
        case .unreadable: return .unreadable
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

    /// Whether the address is in the card's range, whatever the gateway is.
    var isInCardRange: Bool { address.map(CardRange.contains) ?? false }

    /// The same reading without the other connections, which say nothing about the Wi-Fi.
    var wifiOnly: WiFiReading {
        var copy = self
        copy.hasOtherNetwork = false
        copy.hasVPN = false
        return copy
    }

    /// Whether both have the same range and gateway. That is no proof of the same network.
    /// `nil` if a part needed for the comparison was not read.
    func resembles(_ other: WiFiReading) -> Bool? {
        guard let address, let mask, let otherAddress = other.address, let otherMask = other.mask else { return nil }
        guard mask == otherMask, address.raw & mask.raw == otherAddress.raw & mask.raw else { return false }
        if gateways == other.gateways { return true }
        return gateways.isEmpty || other.gateways.isEmpty ? nil : false
    }
}

// MARK: From what macOS reports

/// The answers of CoreWLAN for one adapter. It says "off" and "not joined" also when it failed.
struct WiFiAdapter: Sendable {
    let name: String
    let isOn: Bool
    let isJoined: Bool
}

struct InterfaceAddress: Sendable, Concealed {
    let interface: String
    let address: IPv4
    let mask: IPv4?

    var isTunnel: Bool { ["utun", "ppp", "ipsec", "tun", "tap"].contains { interface.hasPrefix($0) } }
}

extension WiFiReading {
    /// `nil` stands for what could not be read: the list of adapters, one of them, or the addresses.
    init(adapters: [WiFiAdapter?]?, addresses: [InterfaceAddress]?, gateways: (String) -> Set<IPv4>) {
        guard let adapters else {
            self.init(radio: .unreadable)
            return
        }
        let known = adapters.compactMap { $0 }
        guard known.count == adapters.count, let addresses else {
            self.init(radio: .unreadable)
            return
        }
        guard !known.isEmpty else {
            self.init(radio: .missing)
            return
        }
        // An adapter that is off or not joined has no address from a network. If it seems to
        // have one, either the answer is wrong or the address is a leftover that soon goes.
        let usable = addresses.filter { !$0.address.isLinkLocal }
        let isContradicted = known.contains { adapter in
            if adapter.isOn, adapter.isJoined { return false }
            return adapter.isJoined || usable.contains { $0.interface == adapter.name }
        }
        guard !isContradicted else {
            self.init(radio: .unreadable)
            return
        }
        let active = known.filter { $0.isOn }
        guard active.count < 2 else {
            self.init(radio: .several)
            return
        }
        self.init(radio: active.isEmpty ? .off : .on)
        let names = Set(known.map { $0.name })
        let others = usable.filter { !names.contains($0.interface) }
        hasOtherNetwork = others.contains { !$0.isTunnel }
        hasVPN = others.contains { $0.isTunnel }
        guard let adapter = active.first else { return }
        isJoined = adapter.isJoined
        let own = addresses.filter { $0.interface == adapter.name }
        let best = own.first { !$0.address.isLinkLocal } ?? own.first
        address = best?.address
        mask = best?.mask
        self.gateways = gateways(adapter.name)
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
        case .unreadable, .noAdapter, .severalAdapters, .noAddress: kind = .unclear
        }
    }

    /// Whether the Mac may now be on a network of the user that looks just like the card's
    /// hotspot. Wi-Fi that was off or not joined may have gone to one that koe never saw.
    fileprivate var mayLookLikeCard: Bool {
        switch kind {
        case .joined: reading.map { $0.isInCardRange } ?? true
        case .off, .notJoined, .unclear: true
        }
    }
}

public enum SwitchAnswer: Sendable { case yes, no, unknown }

public enum OriginalNetwork: CaseIterable, Sendable {
    /// Only for Wi-Fi that was off or not joined. A network cannot be confirmed without its name.
    case confirmed
    /// Same range and gateway as before.
    case likely
    case different, stillOnCard, notConnected
    /// Joined, but without an IPv4 address. It may be a network that only uses IPv6.
    case noAddress
    case wifiOff, wifiStillOn, unknown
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
        case .unknown:
            // Where Wi-Fi was not joined, the Mac may still be about to leave the card.
            let mayStillLeave = before.kind == .notJoined && place == .cardLike
            isFinal = place != .noAddress && place != .unreadable && !mayStillLeave && !Self.lacksGateway(before, now)
        case .different, .stillOnCard, .notConnected, .noAddress, .wifiOff: isFinal = false
        }
    }

    /// The gateway from before is not there. It may only not have been read yet, or what was
    /// read may be left over from the card.
    private static func lacksGateway(_ before: OriginalWiFi, _ now: WiFiReading) -> Bool {
        guard now.isJoined, let reading = before.reading else { return false }
        return !reading.gateways.isEmpty && now.gateways.isDisjoint(with: reading.gateways)
    }

    private static func left(_ before: OriginalWiFi, _ place: WiFiPlace) -> SwitchAnswer {
        switch place {
        case .off, .notJoined, .elsewhere, .noAdapter: .yes
        case .unreadable, .noAddress, .severalAdapters: .unknown
        case .cardLike: before.mayLookLikeCard ? .unknown : .no
        }
    }

    private static func original(_ before: OriginalWiFi, _ now: WiFiReading, _ place: WiFiPlace) -> OriginalNetwork {
        if before.kind == .unclear || place == .unreadable || place == .noAdapter || place == .severalAdapters { return .unknown }
        if before.kind == .off { return place == .off ? .confirmed : .wifiStillOn }
        if place == .off { return .wifiOff }
        if before.kind == .notJoined, place == .notJoined { return .confirmed }
        if place == .notJoined { return .notConnected }
        if place == .noAddress { return .noAddress }
        if place == .cardLike { return before.mayLookLikeCard ? .unknown : .stillOnCard }
        if before.kind == .notJoined { return .different }
        guard let reading = before.reading else { return .unknown }
        guard let isSimilar = reading.resembles(now) else { return .unknown }
        return isSimilar ? .likely : .different
    }
}
