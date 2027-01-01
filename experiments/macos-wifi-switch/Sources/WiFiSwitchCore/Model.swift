/// 包住网络名称和密码；任何打印、插值或 dump 都只得到占位文字。
public struct Secret: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String
    public init(_ value: String) { self.value = value }
    /// 只在交给系统接口时使用。
    public func reveal() -> String { value }
    public var isEmpty: Bool { value.isEmpty }
    public var description: String { "<已隐藏>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

public struct IPv4: Hashable, Sendable {
    public let raw: UInt32

    public init(raw: UInt32) { self.raw = raw }

    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 else { return nil }
        raw = bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            return nil
        }
        self.init(bytes: parts.compactMap { UInt8($0) })
    }

    /// DHCP 没有成功时系统可能自配 169.254/16，不能当作已经连通。
    public var isLinkLocal: Bool { raw >> 16 == 0xa9fe }
}

/// 卡热点的固定地址，来自 docs/research/getseed-2.5.1原理说明.md §7.1。
public enum CardNetwork {
    public static let gateway = IPv4(raw: 0xc0a8_0001)
    public static let port: UInt16 = 8080
    static func contains(_ address: IPv4) -> Bool { address.raw >> 8 == gateway.raw >> 8 }
}

public enum Place: Equatable, Sendable { case wifiOff, notAssociated, noAddress, cardLike, elsewhere }

public struct Snapshot: Equatable, Sendable {
    public var powerOn: Bool
    public var associated: Bool
    public var name: Secret?
    public var address: IPv4?
    public var mask: IPv4?
    public var gateways: Set<IPv4>
    public var otherNetworkActive: Bool
    public var vpnSuspected: Bool
    public var adminForJoin: Bool
    public var adminForPower: Bool

    public init(powerOn: Bool, associated: Bool, name: Secret? = nil, address: IPv4? = nil, mask: IPv4? = nil,
                gateways: [IPv4] = [], otherNetworkActive: Bool = false, vpnSuspected: Bool = false,
                adminForJoin: Bool = false, adminForPower: Bool = false) {
        self.powerOn = powerOn; self.associated = associated; self.name = name
        self.address = address; self.mask = mask; self.gateways = Set(gateways)
        self.otherNetworkActive = otherNetworkActive; self.vpnSuspected = vpnSuspected
        self.adminForJoin = adminForJoin; self.adminForPower = adminForPower
    }

    public func place() -> Place {
        guard powerOn else { return .wifiOff }
        guard associated else { return .notAssociated }
        guard let address, !address.isLinkLocal else { return .noAddress }
        guard CardNetwork.contains(address) else { return .elsewhere }
        // 热点可能不下发网关，所以缺少网关不排除；明确是别的网关才排除。
        if !gateways.isEmpty && !gateways.contains(CardNetwork.gateway) { return .elsewhere }
        return .cardLike
    }

    var fingerprint: Fingerprint? {
        guard powerOn, associated, let address, let mask, !address.isLinkLocal else { return nil }
        return Fingerprint(network: address.raw & mask.raw, mask: mask.raw, gateways: gateways)
    }

    /// 计划显示之后、动手之前，网络是否仍是同一状态。
    func sameState(as other: Snapshot) -> Bool {
        powerOn == other.powerOn && associated == other.associated && name == other.name
            && fingerprint == other.fingerprint && vpnSuspected == other.vpnSuspected
    }
}

struct Fingerprint: Equatable { let network: UInt32; let mask: UInt32; let gateways: Set<IPv4> }

public enum CardEvidence: Equatable, Sendable { case connected, ambiguous, absent }
public enum Answer: String, Equatable, Sendable { case yes = "是", no = "否", unknown = "无法判断" }

public func cardEvidence(original: Snapshot, now: Snapshot) -> CardEvidence {
    guard now.place() == .cardLike else { return .absent }
    return original.place() == .cardLike ? .ambiguous : .connected
}

public func leftCard(original: Snapshot, now: Snapshot, target: Secret?) -> Answer {
    if now.powerOn, now.associated, let name = now.name, let target { return name == target ? .no : .yes }
    switch now.place() {
    case .wifiOff, .notAssociated, .elsewhere: return .yes
    case .noAddress: return .unknown
    case .cardLike: return original.place() == .cardLike ? .unknown : .no
    }
}

public enum RestoreVerdict: String, Equatable, Sendable {
    case confirmed = "已确认恢复到原状态"
    case likely = "很可能已恢复（网段与网关相同，但没有读到网络名称）"
    case different = "没有恢复：当前状态与原来不同"
    case stillOnCard = "没有恢复：仍连着卡热点"
    case notConnected = "没有恢复：Wi-Fi 已打开，但没有可用连接"
    case wifiStillOff = "没有恢复：Wi-Fi 仍是关闭的"
    case unknown = "无法判断是否恢复，请在 Wi-Fi 菜单里核对"
    public var acceptable: Bool { self == .confirmed || self == .likely }
}

public func restoreVerdict(original: Snapshot, now: Snapshot) -> RestoreVerdict {
    let place = now.place()
    guard original.powerOn else { return now.powerOn ? .different : .confirmed }
    if place == .wifiOff { return .wifiStillOff }
    guard original.associated else {
        if place == .notAssociated { return .confirmed }
        return place == .cardLike ? .stillOnCard : .different
    }
    if place == .notAssociated || place == .noAddress { return .notConnected }
    if let before = original.name, let after = now.name, before == after { return .confirmed }
    if place == .cardLike && original.place() != .cardLike { return .stillOnCard }
    if original.name != nil && now.name != nil { return .different }
    // 原网络恰好与卡同网段时，相同的地址不能证明离开了热点。
    if place == .cardLike { return .unknown }
    guard let before = original.fingerprint else { return .unknown }
    return before == now.fingerprint ? .likely : .different
}

public func isTunnel(_ interface: String) -> Bool {
    ["utun", "ppp", "ipsec", "tun", "tap"].contains { interface.hasPrefix($0) }
}
