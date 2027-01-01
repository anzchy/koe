import CoreWLAN
import Darwin
import Foundation
import Network

/// The only file that asks macOS about the network. It never reads a network's name and
/// calls nothing that could change a connection.
actor SystemNetworkReader: NetworkReader {
    private let wifiPath = NWPathMonitor(requiredInterfaceType: .wifi)
    private let anyPath = NWPathMonitor()
    private var isStarted = false

    deinit {
        wifiPath.cancel()
        anyPath.cancel()
    }

    func wifi() async -> WiFiReading {
        await start()
        let client = CWWiFiClient.shared()
        let adapters = (client.interfaceNames() ?? []).compactMap { client.interface(withName: $0) }
        guard !adapters.isEmpty else { return WiFiReading(radio: .missing) }
        let active = adapters.filter { $0.powerOn() }
        guard active.count < 2 else { return WiFiReading(radio: .several) }

        let addresses = Self.addresses()
        let wifiNames = Set(adapters.compactMap { $0.interfaceName })
        let others = addresses.filter { !wifiNames.contains($0.interface) && !$0.address.isLinkLocal }
        var reading = WiFiReading(radio: active.isEmpty ? .off : .on)
        reading.hasOtherNetwork = others.contains { !Self.isTunnel($0.interface) }
        reading.hasVPN = others.contains { Self.isTunnel($0.interface) }
        guard let adapter = active.first, let name = adapter.interfaceName else { return reading }

        // This mode is readable without the location permission.
        reading.isJoined = adapter.interfaceMode() == .station
        let own = addresses.filter { $0.interface == name }
        let best = own.first { !$0.address.isLinkLocal } ?? own.first
        reading.address = best?.address
        reading.mask = best?.mask
        reading.gateways = Self.gateways(of: name, in: wifiPath.currentPath)
        return reading
    }

    func systemReportsNetwork() async -> Bool {
        await start()
        return anyPath.currentPath.status == .satisfied
    }

    /// A monitor knows nothing until its first report, which always comes.
    private func start() async {
        guard !isStarted else { return }
        isStarted = true
        for monitor in [wifiPath, anyPath] {
            let (reports, first) = AsyncStream<Void>.makeStream()
            monitor.pathUpdateHandler = { _ in
                first.yield()
                first.finish()
            }
            monitor.start(queue: DispatchQueue(label: "koe.network-path"))
            for await _ in reports { break }
        }
    }

    private static func gateways(of interface: String, in path: NWPath) -> Set<IPv4> {
        guard path.availableInterfaces.contains(where: { $0.name == interface }) else { return [] }
        var found: Set<IPv4> = []
        for gateway in path.gateways {
            guard case .hostPort(let host, _) = gateway, case .ipv4(let address) = host else { continue }
            var raw: UInt32 = 0
            for byte in address.rawValue { raw = raw << 8 | UInt32(byte) }
            found.insert(IPv4(raw: raw))
        }
        return found
    }

    private static func isTunnel(_ interface: String) -> Bool {
        ["utun", "ppp", "ipsec", "tun", "tap"].contains { interface.hasPrefix($0) }
    }

    private struct Entry {
        let interface: String
        let address: IPv4
        let mask: IPv4?
    }

    private static func addresses() -> [Entry] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var found: [Entry] = []
        var next = head
        while let entry = next?.pointee {
            next = entry.ifa_next
            let flags = entry.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0,
                  let raw = entry.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET), let address = ipv4(raw) else { continue }
            found.append(Entry(interface: String(cString: entry.ifa_name), address: address, mask: ipv4(entry.ifa_netmask)))
        }
        return found
    }

    private static func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>?) -> IPv4? {
        pointer?.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { IPv4(raw: UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
    }
}
