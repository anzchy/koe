import CoreWLAN
import Darwin
import Foundation
import Network

/// The only file that asks macOS about the network. It never reads a network's name and
/// calls nothing that could change a connection.
actor SystemNetworkReader: NetworkReader {
    private let wifiPath = NWPathMonitor(requiredInterfaceType: .wifi)
    private let anyPath = NWPathMonitor()
    private var startup: Task<Void, Never>?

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
        // A task of its own: a cancelled caller must not leave the next one without a report.
        let monitors = [wifiPath, anyPath]
        let started = startup ?? Task {
            for monitor in monitors {
                let (reports, first) = AsyncStream<Void>.makeStream()
                monitor.pathUpdateHandler = { _ in
                    first.yield()
                    first.finish()
                }
                monitor.start(queue: DispatchQueue(label: "koe.network-path"))
                for await _ in reports { break }
            }
        }
        startup = started
        await started.value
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
                  let raw = entry.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET), let address = address(raw) else { continue }
            found.append(InterfaceAddress(interface: String(cString: entry.ifa_name), address: address, mask: entry.ifa_netmask.map { mask(bytes(of: $0)) }))
        }
        return found
    }

    /// As many bytes as the structure itself says it has. The length is its first byte.
    private static func bytes(of pointer: UnsafeMutablePointer<sockaddr>) -> UnsafeRawBufferPointer {
        let raw = UnsafeRawPointer(pointer)
        return UnsafeRawBufferPointer(start: raw, count: Int(raw.load(as: UInt8.self)))
    }

    private static func address(_ pointer: UnsafeMutablePointer<sockaddr>) -> IPv4? {
        let bytes = bytes(of: pointer)
        return bytes.count >= MemoryLayout<sockaddr_in>.size ? mask(bytes) : nil
    }

    /// The four bytes after length, family and port. macOS cuts the zeros at the end off a
    /// mask, so what is missing is zero.
    static func mask(_ bytes: some Sequence<UInt8>) -> IPv4 {
        let given = bytes.dropFirst(4).prefix(4)
        let all = Array(given) + [0, 0, 0, 0]
        return IPv4(raw: all.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
    }
}
