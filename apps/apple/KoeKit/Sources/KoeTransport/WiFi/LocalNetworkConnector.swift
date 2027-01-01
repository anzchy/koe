#if canImport(Network)
import Foundation
import Network

// Plain TCP to an already reachable local address. It never joins, leaves or
// inspects a Wi-Fi network; that is the caller's separate, confirmed step.
public struct LocalNetworkConnector: WiFiByteConnecting {
    public init() {}
    public func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream {
        guard let address = IPv4Address(endpoint.address), let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw WiFiTransferFailure.invalidEndpoint
        }
        let stream = LocalNetworkStream(NWConnection(host: .ipv4(address), port: port, using: Self.parameters()))
        do { try await stream.open(timeout: timeout); return stream }
        catch { await stream.close(); throw error }
    }
    private static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }
}

// All mutable state is confined to `queue`, which also runs every NWConnection
// callback. Each continuation is taken out of its field before it is resumed.
private final class LocalNetworkStream: WiFiByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "koe.wifi.stream")
    private var opening: CheckedContinuation<Void, any Error>?
    private var closers: [CheckedContinuation<Void, Never>] = []
    private var started = false
    private var ended = false // the peer finished sending
    private var stopped = false // closed or cancelled here; outranks anything the peer did
    private var released = false // the connection reported .cancelled

    init(_ connection: NWConnection) { self.connection = connection }

    func open(timeout: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    self.opening = continuation
                    self.started = true
                    self.connection.stateUpdateHandler = { [weak self] in self?.changed($0) }
                    self.connection.start(queue: self.queue)
                    let parts = timeout.components
                    let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                    self.queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                        self?.finishOpening(.failure(WiFiTransferFailure.timedOut))
                    }
                }
            }
        } onCancel: { queue.async { self.stop() } }
    }
    private func changed(_ state: NWConnection.State) {
        switch state {
        case .ready: finishOpening(.success(()))
        // Waiting may still resolve (for example the local-network prompt), so it
        // is bounded by the timeout. An active refusal cannot resolve by waiting.
        case .waiting(.posix(.ECONNREFUSED)), .failed: finishOpening(.failure(WiFiTransferFailure.connectionFailed))
        case .cancelled:
            released = true
            connection.stateUpdateHandler = nil
            finishOpening(.failure(WiFiTransferFailure.disconnected))
            let waiting = closers; closers.removeAll()
            for closer in waiting { closer.resume() }
        default: break
        }
    }
    private func finishOpening(_ result: Result<Void, any Error>) {
        let continuation = opening; opening = nil
        continuation?.resume(with: result)
    }
    private func stop() {
        guard !stopped else { return }
        stopped = true
        finishOpening(.failure(CancellationError()))
        if started { connection.cancel() }
    }

    func send(_ bytes: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    self.connection.send(content: bytes, completion: .contentProcessed { error in
                        if self.stopped { continuation.resume(throwing: CancellationError()) }
                        else if error == nil { continuation.resume() }
                        else { continuation.resume(throwing: WiFiTransferFailure.disconnected) }
                    })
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
                    self.connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, complete, error in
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
