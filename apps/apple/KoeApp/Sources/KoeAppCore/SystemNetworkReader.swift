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
        // `nil` means that reading failed, and is passed on as such.
        let adapters: [WiFiAdapter?]? = client.interfaceNames()?.map { (name: String) -> WiFiAdapter? in
            guard let adapter = client.interface(withName: name) else { return nil }
            // This mode is readable without the location permission.
            return WiFiAdapter(name: name, isOn: adapter.powerOn(), isJoined: adapter.interfaceMode() == .station)
        }
        let path = wifiPath.currentPath
        return WiFiReading(adapters: adapters, addresses: Self.addresses()) { Self.gateways(of: $0, in: path) }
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

    /// `nil` if the list could not be read.
    private static func addresses() -> [InterfaceAddress]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var found: [InterfaceAddress] = []
        var next = head
        while let entry = next?.pointee {
            next = entry.ifa_next
            let flags = entry.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0,
                  let raw = entry.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET), let address = ipv4(raw) else { continue }
            found.append(InterfaceAddress(interface: String(cString: entry.ifa_name), address: address, mask: ipv4(entry.ifa_netmask)))
        }
        return found
    }

    private static func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>?) -> IPv4? {
        pointer?.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { IPv4(raw: UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
    }
}
