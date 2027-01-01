import CoreWLAN
import Darwin
import Foundation
import Network
import WiFiSwitchCore

/// 唯一接触系统网络的文件。只用公开接口，不读钥匙串，不启动子进程。
final class SystemWiFi: WiFiControl {
    private let client = CWWiFiClient.shared()
    private let interface: CWInterface
    private let name: String
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var target: CWNetwork?

    init?(interface requested: String?) {
        let client = CWWiFiClient.shared()
        let names = client.interfaceNames() ?? []
        if let requested, !names.contains(requested) { return nil }
        guard let found = requested == nil ? client.interface() : client.interface(withName: requested),
              let name = found.interfaceName else { return nil }
        interface = found
        self.name = name
        let ready = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { _ in ready.signal() }
        monitor.start(queue: DispatchQueue(label: "wifi-switch-probe.path"))
        _ = ready.wait(timeout: .now() + 3)
    }

    deinit { monitor.cancel() }

    var interfaceCount: Int { client.interfaceNames()?.count ?? 0 }

    func snapshot() -> Snapshot {
        let addresses = Self.addresses()
        let own = addresses.first { $0.interface == name && !$0.address.isLinkLocal }
            ?? addresses.first { $0.interface == name }
        let others = addresses.filter { $0.interface != name && !$0.address.isLinkLocal }
        let path = monitor.currentPath
        let gateways: [IPv4] = path.availableInterfaces.contains { $0.name == name } ? path.gateways.compactMap {
            guard case let .hostPort(host, _) = $0, case let .ipv4(address) = host else { return nil }
            return IPv4(bytes: [UInt8](address.rawValue))
        } : []
        let configuration = interface.configuration()
        return Snapshot(
            powerOn: interface.powerOn(),
            associated: interface.interfaceMode() == .station,
            name: interface.ssid().map { Secret($0) },
            address: own?.address, mask: own?.mask, gateways: gateways,
            otherNetworkActive: others.contains { !isTunnel($0.interface) },
            vpnSuspected: others.contains { isTunnel($0.interface) },
            adminForJoin: configuration?.requireAdministratorForAssociation ?? false,
            adminForPower: configuration?.requireAdministratorForPower ?? false)
    }

    func setPower(_ on: Bool) throws { try system { try interface.setPower(on) } }

    func locate(_ name: Secret) throws { target = try find(name) }

    func join(_ secret: Secret) throws {
        guard let target else { throw ProbeError.targetNotFound }
        try system { try interface.associate(to: target, password: secret.reveal()) }
    }

    func rejoin(_ name: Secret) throws {
        let network = try find(name)
        try system { try interface.associate(to: network, password: nil) }
    }

    func disassociate() { interface.disassociate() }

    func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    /// 包含电脑睡眠的时间，不受修改系统时间影响。
    func uptime() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }

    /// 只确认 TCP 能建立，随即断开，不发送数据。
    func cardPort() -> PortResult {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .wifi
        let raw = CardNetwork.gateway.raw
        let bytes = Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: raw >> UInt32($0)) })
        guard let address = IPv4Address(bytes), let port = NWEndpoint.Port(rawValue: CardNetwork.port) else {
            return .unreachable
        }
        let connection = NWConnection(host: .ipv4(address), port: port, using: parameters)
        let result = PortBox()
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready: result.finish(.reachable)
            case .failed: result.finish(.unreachable)
            case .waiting:
                if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied { result.finish(.denied) }
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "wifi-switch-probe.port"))
        defer { connection.cancel() }
        return result.wait(seconds: 3)
    }

    /// 读不到名称时，只有恰好一个结果才采用；加入后仍要核对地址。
    private func find(_ name: Secret) throws -> CWNetwork {
        var found: Set<CWNetwork> = []
        try system { found = try interface.scanForNetworks(withName: name.reveal()) }
        if let exact = found.filter({ $0.ssid == name.reveal() }).max(by: { $0.rssiValue < $1.rssiValue }) { return exact }
        let unnamed = found.filter { $0.ssid == nil }
        guard let only = unnamed.first else { throw ProbeError.targetNotFound }
        guard unnamed.count == 1 else { throw ProbeError.targetAmbiguous }
        return only
    }

    /// 丢弃系统错误文字，只留域和代码。
    private func system(_ body: () throws -> Void) throws {
        do { try body() } catch {
            let error = error as NSError
            throw ProbeError.system(domain: error.domain, code: error.code)
        }
    }

    private static func addresses() -> [(interface: String, address: IPv4, mask: IPv4?)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>?) -> IPv4? {
            guard let pointer else { return nil }
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                IPv4(raw: UInt32(bigEndian: $0.pointee.sin_addr.s_addr))
            }
        }
        return sequence(first: head, next: { $0.pointee.ifa_next }).compactMap { entry in
            let item = entry.pointee
            guard let raw = item.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET),
                  item.ifa_flags & UInt32(IFF_UP) != 0, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = ipv4(raw) else { return nil }
            return (String(cString: item.ifa_name), address, ipv4(item.ifa_netmask))
        }
    }
}

private final class PortBox: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var value: PortResult?

    func finish(_ result: PortResult) {
        let first = lock.withLock { () -> Bool in
            guard value == nil else { return false }
            value = result
            return true
        }
        if first { done.signal() }
    }

    func wait(seconds: Double) -> PortResult {
        _ = done.wait(timeout: .now() + seconds)
        return lock.withLock { value ?? .unreachable }
    }
}
