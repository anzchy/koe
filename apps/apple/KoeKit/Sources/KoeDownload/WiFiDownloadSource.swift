import Foundation
import KoeProtocol
import KoeSession
import KoeTransport

public struct WiFiDownloadTiming: Sendable {
    public let connect: Duration
    public let trailingQuiet: Duration
    public init(connect: Duration = .seconds(10), trailingQuiet: Duration = .milliseconds(250)) {
        self.connect = connect; self.trailingQuiet = trailingQuiet
    }
}

// Wi-Fi as a second transport behind the existing DownloadQueue. This type owns
// sockets only: selection rules stay in DownloadSelectionVerifier, and size,
// coverage, Ogg, digest, publication and registration stay with the queue.
//
// Order per batch: approve(...) while Bluetooth can still read the list, open the
// hotspot, let the queue run, close the hotspot. Bluetooth then holds the hotspot
// connection, so a second live list read is not available for each file.
public actor WiFiDownloadSource: DownloadSource {
    private struct Active {
        let attempt: UUID
        let opening: Task<any WiFiByteStream, any Error>
        var closing = false
    }
    private let verifier: DownloadSelectionVerifier
    private let hotspot: HotspotController
    private let hotspotSession: SessionContext
    private let network: any WiFiByteConnecting
    private let endpoint: @Sendable () async throws -> WiFiEndpoint
    private let timing: WiFiDownloadTiming
    private var approved: [DownloadRequest] = []
    private var active: Active?
    private var used: Set<UUID> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    // `hotspotSession` is the authenticated session of the connection that
    // controls the hotspot. `endpoint` is asked for each file, after joining.
    public init(verifier: DownloadSelectionVerifier, hotspot: HotspotController, hotspotSession: SessionContext,
                network: any WiFiByteConnecting, endpoint: @escaping @Sendable () async throws -> WiFiEndpoint,
                timing: WiFiDownloadTiming = WiFiDownloadTiming()) {
        self.verifier = verifier; self.hotspot = hotspot; self.hotspotSession = hotspotSession
        self.network = network; self.endpoint = endpoint; self.timing = timing
    }

    // Full existing selection check against a fresh list. Replaces any earlier
    // approval, and refuses a hotspot that belongs to another card.
    public func approve(_ requests: [DownloadRequest]) async -> DownloadVerification {
        approved = []
        guard requests.allSatisfy({ $0.session.identity == hotspotSession.identity && $0.session.firmware == hotspotSession.firmware }) else { return .changed }
        let result = await verifier.check(requests)
        if case .unchanged = result { approved = requests }
        return result
    }
    public func verify(_ request: DownloadRequest) async -> DownloadVerification {
        guard approved.contains(request) else { return .changed }
        return await hotspot.isOpen ? .unchanged : .unknown
    }

    public func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        guard active == nil else { throw DownloadIssue.busy }
        guard approved.contains(request), case .verifiedSerial(let serial) = request.session.identity else { throw DownloadIssue.reselectRequired }
        guard used.insert(attempt).inserted else { throw DownloadIssue.staleAttempt }
        let file = try BluetoothDownloadRequest(generation: request.session.generation, attempt: attempt, verifiedSerial: serial,
                                                originalName: request.entry.originalName, byteCount: request.entry.byteCount)
        let hotspot = hotspot, network = network, endpoint = endpoint, timing = timing
        let opening = Task { () async throws -> any WiFiByteStream in
            guard await hotspot.isOpen else { throw DownloadIssue.sendUnconfirmed }
            let stream = try await network.connect(to: endpoint(), timeout: timing.connect)
            do {
                try Task.checkCancellation()
                try await stream.send(WiFiFileRequest.encoded(file))
                return stream
            } catch { await stream.close(); throw error }
        }
        active = Active(attempt: attempt, opening: opening)
        do {
            let stream = try await withTaskCancellationHandler { try await opening.value } onCancel: { opening.cancel() }
            guard active?.attempt == attempt, active?.closing == false else { throw DownloadIssue.cancelled }
            let reader = WiFiTransferReader(attempt: attempt, stream: stream, receiver: WiFiDownloadReceiver(request: file), quiet: timing.trailingQuiet)
            // Pull based: a slow disk slows the socket instead of growing a queue.
            return DownloadTransferStart(outcome: .sent, input: AsyncThrowingStream(unfolding: { try await reader.next() }))
        } catch {
            await end(attempt: attempt)
            throw error
        }
    }
    // Returns only after this attempt's socket is closed; nothing it still had in
    // flight can reach a later attempt, which always gets its own connection.
    public func end(attempt: UUID) async {
        guard let current = active, current.attempt == attempt else { return }
        if current.closing { await withCheckedContinuation { waiters.append($0) }; return }
        active?.closing = true
        current.opening.cancel()
        if let stream = try? await current.opening.value { await stream.close() }
        active = nil
        let waiting = waiters; waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

// Serves one file to one consumer and holds at most one read plus one partial frame.
private actor WiFiTransferReader {
    private static let readBytes = 16_384
    private let attempt: UUID
    private let stream: any WiFiByteStream
    private let quiet: Duration
    private var receiver: WiFiDownloadReceiver
    private var finished = false
    init(attempt: UUID, stream: any WiFiByteStream, receiver: WiFiDownloadReceiver, quiet: Duration) {
        self.attempt = attempt; self.stream = stream; self.receiver = receiver; self.quiet = quiet
    }
    func next() async throws -> DownloadInput? {
        guard !finished else { return nil }
        do {
            while !receiver.completed {
                guard let bytes = try await stream.receive(upTo: Self.readBytes) else { throw WiFiTransferFailure.truncated }
                let wire = try receiver.append(bytes)
                if !wire.isEmpty { return .bytes(attempt: attempt, wire) }
            }
            // The card sends no end-of-window marker after "done". Require a short
            // silence (or the peer's close) and shut the socket before reporting
            // the window as ended, so no later byte can follow a saved file.
            guard await !hasTrailingBytes() else { throw WiFiTransferFailure.trailingData }
            try Task.checkCancellation()
            finished = true
            await stream.close()
            return .windowEnded(attempt: attempt)
        } catch {
            finished = true
            await stream.close()
            throw Self.issue(error)
        }
    }
    private func hasTrailingBytes() async -> Bool {
        let stream = stream, quiet = quiet
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                // An ended or reset connection carries no extra data.
                guard let bytes = try? await stream.receive(upTo: 1) else { return false }
                return !bytes.isEmpty
            }
            group.addTask { try? await ContinuousClock().sleep(for: quiet); return false }
            let extra = await group.next() ?? false
            group.cancelAll()
            return extra
        }
    }
    private static func issue(_ error: any Error) -> DownloadIssue {
        switch error {
        case is CancellationError: return .cancelled
        case let issue as DownloadIssue: return issue
        case WiFiTransferFailure.sizeMismatch: return .invalidSize
        case WiFiTransferFailure.truncated, WiFiTransferFailure.disconnected: return .missingCompletion
        default: return .invalidTransfer
        }
    }
}
