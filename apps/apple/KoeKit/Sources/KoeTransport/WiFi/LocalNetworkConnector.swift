#if canImport(Network)
import Foundation
import Network

// Plain TCP to an already reachable local address, over Wi-Fi only. It never joins,
// leaves or inspects a Wi-Fi network; that is the caller's separate, confirmed step.
public struct LocalNetworkConnector: WiFiByteConnecting {
    typealias LinkFactory = @Sendable (WiFiEndpoint) throws -> any LocalNetworkLink
    typealias Deadline = @Sendable (Duration, DispatchQueue, @escaping @Sendable () -> Void) -> Void
    private let makeLink: LinkFactory
    private let deadline: Deadline

    public init() { self.init(interface: .wifi) }
    // Internal on purpose: only tests may use loopback, a scripted link or a
    // manual deadline. Users of the package can build the Wi-Fi connector only.
    init(interface: NWInterface.InterfaceType) {
        self.init(link: { try Self.systemLink(to: $0, over: interface) }, deadline: Self.systemDeadline)
    }
    init(link: @escaping LinkFactory, deadline: @escaping Deadline) { makeLink = link; self.deadline = deadline }

    public func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream {
        let stream = LocalNetworkStream(try makeLink(endpoint), deadline: deadline)
        do { try await stream.open(timeout: timeout); return stream }
        catch { await stream.close(); throw error }
    }
    func link(to endpoint: WiFiEndpoint) throws -> any LocalNetworkLink { try makeLink(endpoint) }

    private static func systemLink(to endpoint: WiFiEndpoint, over interface: NWInterface.InterfaceType) throws -> SystemNetworkLink {
        guard let address = IPv4Address(endpoint.address), let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw WiFiTransferFailure.invalidEndpoint
        }
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.requiredInterfaceType = interface
        return SystemNetworkLink(NWConnection(host: .ipv4(address), port: port, using: parameters), interface: interface)
    }
    private static func systemDeadline(_ timeout: Duration, _ queue: DispatchQueue, _ fire: @escaping @Sendable () -> Void) {
        let parts = timeout.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        queue.asyncAfter(deadline: .now() + seconds, execute: fire)
    }
}

// What the system says about the route of one connection.
struct LocalNetworkPath: Equatable, Sendable {
    let status: NWPath.Status
    let reason: NWPath.UnsatisfiedReason
    let usesRequiredInterface: Bool
}

// The part of NWConnection used here, so tests can script states that need a
// permission prompt or a missing network. Callbacks arrive on the start queue.
protocol LocalNetworkLink: AnyObject, Sendable {
    func start(on queue: DispatchQueue, states: @escaping @Sendable (NWConnection.State) -> Void)
    func path() -> LocalNetworkPath?
    func send(_ bytes: Data, completion: @escaping @Sendable (NWError?) -> Void)
    func receive(upTo maximum: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void)
    func cancel()
}

final class SystemNetworkLink: LocalNetworkLink, @unchecked Sendable {
    let connection: NWConnection
    private let interface: NWInterface.InterfaceType
    init(_ connection: NWConnection, interface: NWInterface.InterfaceType) { self.connection = connection; self.interface = interface }
    func start(on queue: DispatchQueue, states: @escaping @Sendable (NWConnection.State) -> Void) {
        connection.stateUpdateHandler = { [weak connection = self.connection] state in
            if case .cancelled = state { connection?.stateUpdateHandler = nil }
            states(state)
        }
        connection.start(queue: queue)
    }
    func path() -> LocalNetworkPath? {
        guard let path = connection.currentPath else { return nil }
        return LocalNetworkPath(status: path.status, reason: path.unsatisfiedReason, usesRequiredInterface: path.usesInterfaceType(interface))
    }
    func send(_ bytes: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        connection.send(content: bytes, completion: .contentProcessed { completion($0) })
    }
    func receive(upTo maximum: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, complete, error in completion(data, complete, error) }
    }
    func cancel() { connection.cancel() }
}

// Names a reason only when the system gives it. `error` is the one from the current
// waiting or failed state, nil while the connection is still being attempted.
enum LocalNetworkVerdict {
    static func failure(path: LocalNetworkPath?, error: NWError?) -> WiFiTransferFailure {
        if error == .posix(.ECONNREFUSED) { return .connectionRefused }
        if let path, path.status == .unsatisfied {
            switch path.reason {
            case .localNetworkDenied: return .localNetworkDenied
            case .wifiDenied: return .wifiUnavailable
            // No reason given. Without any Wi-Fi interface on the path there is no
            // usable Wi-Fi; with one, the cause is not known.
            case .notAvailable: return path.usesRequiredInterface ? .connectionFailed : .wifiUnavailable
            default: return .connectionFailed
            }
        }
        return error == nil || error == .posix(.ETIMEDOUT) ? .timedOut : .connectionFailed
    }
}

// All mutable state is confined to `queue`, which also runs every link
// callback. Each continuation is taken out of its field before it is resumed.
private final class LocalNetworkStream: WiFiByteStream, @unchecked Sendable {
    private let link: any LocalNetworkLink
    private let deadline: LocalNetworkConnector.Deadline
    private let queue = DispatchQueue(label: "koe.wifi.stream")
    private var opening: CheckedContinuation<Void, any Error>?
    private var closers: [CheckedContinuation<Void, Never>] = []
    private var waitingError: NWError?
    private var started = false
    private var ended = false // the peer finished sending
    private var stopped = false // closed or cancelled here; outranks anything the peer did
    private var released = false // the connection reported .cancelled

    init(_ link: any LocalNetworkLink, deadline: @escaping LocalNetworkConnector.Deadline) { self.link = link; self.deadline = deadline }

    func open(timeout: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    self.opening = continuation
                    self.started = true
                    self.link.start(on: self.queue) { [weak self] in self?.changed($0) }
                    self.deadline(timeout, self.queue) { [weak self] in self?.expired() }
                }
            }
        } onCancel: { queue.async { self.stop() } }
    }
    private func changed(_ state: NWConnection.State) {
        switch state {
        // A VPN can override the interface an app asked for, so check the real one.
        case .ready: finishOpening(link.path()?.usesRequiredInterface == true ? .success(()) : .failure(WiFiTransferFailure.wifiUnavailable))
        // An active refusal cannot resolve by waiting.
        case .waiting(.posix(.ECONNREFUSED)): finishOpening(.failure(WiFiTransferFailure.connectionRefused))
        // Anything else may: while the local-network prompt is open the system
        // already reports a denial, then retries by itself once the user allows it.
        case .waiting(let error): waitingError = error
        case .preparing: waitingError = nil
        case .failed(let error): finishOpening(.failure(LocalNetworkVerdict.failure(path: link.path(), error: error)))
        case .cancelled:
            released = true
            finishOpening(.failure(WiFiTransferFailure.disconnected))
            let waiting = closers; closers.removeAll()
            for closer in waiting { closer.resume() }
        default: break
        }
    }
    private func expired() {
        guard opening != nil else { return }
        finishOpening(.failure(LocalNetworkVerdict.failure(path: link.path(), error: waitingError)))
    }
    private func finishOpening(_ result: Result<Void, any Error>) {
        let continuation = opening; opening = nil
        continuation?.resume(with: result)
    }
    private func stop() {
        guard !stopped else { return }
        stopped = true
        finishOpening(.failure(CancellationError()))
        if started { link.cancel() }
    }

    func send(_ bytes: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    self.link.send(bytes) { error in
                        if self.stopped { continuation.resume(throwing: CancellationError()) }
                        else if error == nil { continuation.resume() }
                        else { continuation.resume(throwing: WiFiTransferFailure.disconnected) }
                    }
                }
            }
        } onCancel: { queue.async { self.stop() } }
    }
    // Pull only: nothing more is read from the socket until the caller asks, so
    // the kernel window, not app memory, absorbs a faster card.
    func receive(upTo maximum: Int) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
                queue.async {
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    guard !self.ended else { continuation.resume(returning: nil); return }
                    self.link.receive(upTo: maximum) { data, complete, error in
                        // A connection cancelled here can also finish a pending read as
                        // "complete, no error". That is not the peer's orderly end.
                        guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                        if complete { self.ended = true }
                        if let data, !data.isEmpty { continuation.resume(returning: data) }
                        else if error == nil, complete { continuation.resume(returning: nil) }
                        else { continuation.resume(throwing: WiFiTransferFailure.disconnected) }
                    }
                }
            }
        } onCancel: { queue.async { self.stop() } }
    }
    func close() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.stop()
                if self.released || !self.started { continuation.resume() } else { self.closers.append(continuation) }
            }
        }
    }
}
#endif
