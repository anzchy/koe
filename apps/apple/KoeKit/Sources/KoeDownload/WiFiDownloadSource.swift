import Foundation
import KoeProtocol
import KoeSession
import KoeTransport

public struct WiFiDownloadTiming: Sendable {
    public let connect: Duration
    public let trailingQuiet: Duration
    // Longest time from starting the list check to starting the hotspot. Time spent
    // with the hotspot open does not count; a long batch is not cut short by it.
    public let approvalLifetime: Duration
    public init(connect: Duration = .seconds(10), trailingQuiet: Duration = .milliseconds(250), approvalLifetime: Duration = .seconds(120)) {
        self.connect = connect; self.trailingQuiet = trailingQuiet; self.approvalLifetime = approvalLifetime
    }
}

// Result of connecting to the card's file port without sending anything.
public enum WiFiPortCheck: Equatable, Sendable {
    case reachable // something accepted the connection; NOT evidence that it is the card
    case refused, timedOut, localNetworkDenied, wifiUnavailable, cancelled
    case unknown // not connected, and the system gave no usable reason
    case busy // a download or another check is running
    case reselectRequired // no current approval, or the hotspot was opened too late
    case hotspotNotOpen
}

// Evidence of one real, successful list check, issued only by the source that ran
// it. It holds no "valid" flag: every use asks that source again whether this check
// is still the current one and its hotspot is still open to the same card.
public struct WiFiBatchApproval: Sendable {
    let id: UUID
    let baseline: ListSnapshot
    let issuer: WiFiDownloadSource
    // `snapshot` is the list the user selected from; it must be the checked one.
    public func confirm(_ request: DownloadRequest, listedIn snapshot: ListSnapshot) async -> DownloadVerification {
        guard snapshot == baseline else { return .changed }
        return await issuer.standing(of: id, request)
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
    private struct Approval {
        let id: UUID
        let requests: [DownloadRequest]
        let checkStarted: ContinuousClock.Instant
    }
    private let verifier: DownloadSelectionVerifier
    private let hotspot: HotspotController
    private let hotspotSession: SessionContext
    private let network: any WiFiByteConnecting
    private let endpoint: @Sendable () async throws -> WiFiEndpoint
    private let timing: WiFiDownloadTiming
    private let onCardConfirmed: (@Sendable (DownloadRequest) -> Void)?
    private var approval: Approval?
    private var latestCheck: UUID?
    private var active: Active?
    private var checkingPort = false
    private var used: Set<UUID> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    // `hotspotSession` is the authenticated session of the connection that
    // controls the hotspot. `endpoint` is asked for each file, after joining.
    // `onCardConfirmed` runs once per attempt, when the first real reply to that file
    // request is well formed and has its exact size. It must return quickly. It says
    // nothing about the rest of the file, and never runs after `end` was called.
    public init(verifier: DownloadSelectionVerifier, hotspot: HotspotController, hotspotSession: SessionContext,
                network: any WiFiByteConnecting, endpoint: @escaping @Sendable () async throws -> WiFiEndpoint,
                timing: WiFiDownloadTiming = WiFiDownloadTiming(),
                onCardConfirmed: (@Sendable (DownloadRequest) -> Void)? = nil) {
        self.verifier = verifier; self.hotspot = hotspot; self.hotspotSession = hotspotSession
        self.network = network; self.endpoint = endpoint; self.timing = timing
        self.onCardConfirmed = onCardConfirmed
    }

    // Full existing selection check against a fresh list. Replaces any earlier
    // approval, refuses a hotspot that belongs to another card, and counts only if
    // it finished before the hotspot was first used.
    public func approve(_ requests: [DownloadRequest]) async -> DownloadVerification {
        let id = UUID(), started = ContinuousClock.now
        latestCheck = id; approval = nil
        guard requests.allSatisfy({ $0.session.identity == hotspotSession.identity && $0.session.firmware == hotspotSession.firmware }) else { return .changed }
        let result = await verifier.check(requests)
        guard case .unchanged = result else { return result }
        guard await hotspot.isUnused, latestCheck == id else { return .unknown }
        approval = Approval(id: id, requests: requests, checkStarted: started)
        return .unchanged
    }
    // For DownloadRegistrationPolicy. Nil unless the latest check succeeded.
    public var approvedBatch: WiFiBatchApproval? {
        approval.map { WiFiBatchApproval(id: $0.id, baseline: verifier.baseline, issuer: self) }
    }
    public func verify(_ request: DownloadRequest) async -> DownloadVerification {
        guard let approval else { return .changed }
        return await standing(of: approval.id, request)
    }
    // No card traffic: the approved selection, the age of the check, and the live
    // state of the one Bluetooth connection that holds the hotspot.
    func standing(of id: UUID, _ request: DownloadRequest) async -> DownloadVerification {
        guard let current = approval, current.id == id, current.requests.contains(request) else { return .changed }
        return await standing(of: id)
    }
    private func standing(of id: UUID) async -> DownloadVerification {
        guard let current = approval, current.id == id else { return .changed }
        if let opened = await hotspot.openingStarted, current.checkStarted.duration(to: opened) > timing.approvalLifetime { return .changed }
        let open = await hotspot.isOpen
        guard approval?.id == id else { return .changed } // replaced while waiting
        return open ? .unchanged : .unknown
    }
    private func requireStanding(of id: UUID, _ request: DownloadRequest) async throws {
        switch await standing(of: id, request) {
        case .unchanged: return
        case .changed: throw DownloadIssue.reselectRequired
        case .unknown: throw DownloadIssue.sendUnconfirmed
        }
    }

    // Connects to the file port, sends nothing, and returns once that connection is
    // closed. Needs the same approval and open hotspot as a download, before and
    // after connecting. Uses no attempt and leaves the approval as it was.
    public func checkPort() async -> WiFiPortCheck {
        guard active == nil, !checkingPort else { return .busy }
        guard let id = approval?.id else { return .reselectRequired }
        checkingPort = true
        defer { checkingPort = false }
        if let refusal = await portRefusal(of: id) { return refusal }
        guard !Task.isCancelled else { return .cancelled }
        do {
            let stream = try await network.connect(to: endpoint(), timeout: timing.connect)
            await stream.close()
        } catch { return Task.isCancelled ? .cancelled : Self.portCheck(error) }
        let refusal = await portRefusal(of: id)
        return Task.isCancelled ? .cancelled : refusal ?? .reachable
    }
    private func portRefusal(of id: UUID) async -> WiFiPortCheck? {
        switch await standing(of: id) {
        case .unchanged: return nil
        case .changed: return .reselectRequired
        case .unknown: return .hotspotNotOpen
        }
    }
    private static func portCheck(_ error: any Error) -> WiFiPortCheck {
        switch error {
        case is CancellationError: return .cancelled
        case WiFiTransferFailure.connectionRefused: return .refused
        case WiFiTransferFailure.timedOut: return .timedOut
        case WiFiTransferFailure.localNetworkDenied: return .localNetworkDenied
        case WiFiTransferFailure.wifiUnavailable: return .wifiUnavailable
        default: return .unknown
        }
    }
    private func cardReplied(to request: DownloadRequest, attempt: UUID) {
        guard let active, active.attempt == attempt, !active.closing else { return }
        onCardConfirmed?(request)
    }

    public func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        guard active == nil, !checkingPort else { throw DownloadIssue.busy }
        guard let approval, approval.requests.contains(request), case .verifiedSerial(let serial) = request.session.identity else { throw DownloadIssue.reselectRequired }
        guard used.insert(attempt).inserted else { throw DownloadIssue.staleAttempt }
        let file = try BluetoothDownloadRequest(generation: request.session.generation, attempt: attempt, verifiedSerial: serial,
                                                originalName: request.entry.originalName, byteCount: request.entry.byteCount)
        let approvalID = approval.id, network = network, endpoint = endpoint, timing = timing
        let opening = Task { () async throws -> any WiFiByteStream in
            try await self.requireStanding(of: approvalID, request)
            let stream = try await network.connect(to: endpoint(), timeout: timing.connect)
            do {
                // Connecting can take seconds; ask again right before the request.
                try await self.requireStanding(of: approvalID, request)
                try Task.checkCancellation()
                try await stream.send(WiFiFileRequest.encoded(file))
                return stream
            } catch { await stream.close(); throw error }
        }
        active = Active(attempt: attempt, opening: opening)
        do {
            let stream = try await withTaskCancellationHandler { try await opening.value } onCancel: { opening.cancel() }
            guard active?.attempt == attempt, active?.closing == false else { throw DownloadIssue.cancelled }
            let reader = WiFiTransferReader(attempt: attempt, stream: stream, receiver: WiFiDownloadReceiver(request: file), quiet: timing.trailingQuiet,
                                            confirmed: { await self.cardReplied(to: request, attempt: attempt) })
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
    private let confirmed: @Sendable () async -> Void
    private var announced = false
    private var finished = false
    init(attempt: UUID, stream: any WiFiByteStream, receiver: WiFiDownloadReceiver, quiet: Duration,
         confirmed: @escaping @Sendable () async -> Void) {
        self.attempt = attempt; self.stream = stream; self.receiver = receiver; self.quiet = quiet; self.confirmed = confirmed
    }
    // Once, as soon as the receiver accepted the first reply, even if later bytes
    // of the same read are bad.
    private func announceCard() async {
        guard receiver.declared, !announced else { return }
        announced = true
        await confirmed()
    }
    func next() async throws -> DownloadInput? {
        guard !finished else { return nil }
        do {
            while !receiver.completed {
                guard let bytes = try await stream.receive(upTo: Self.readBytes) else { throw WiFiTransferFailure.truncated }
                let wire: Data
                do { wire = try receiver.append(bytes) } catch { await announceCard(); throw error }
                await announceCard()
                if !wire.isEmpty { return .bytes(attempt: attempt, wire) }
            }
            // The card sends no end-of-window marker after "done". Require a short
            // silence (or the peer's close) and shut the socket before reporting
            // the window as ended, so no later byte can follow a saved file.
            guard try await !hasTrailingBytes() else { throw WiFiTransferFailure.trailingData }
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
    // False needs evidence: the quiet time passed, or the PEER ended or reset the
    // connection. Stopping here (cancellation, close) throws instead.
    private func hasTrailingBytes() async throws -> Bool {
        let stream = stream, quiet = quiet
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                do { return try await stream.receive(upTo: 1)?.isEmpty == false }
                catch WiFiTransferFailure.disconnected { return false }
            }
            group.addTask { try await ContinuousClock().sleep(for: quiet); return false }
            return try await group.next() ?? false
        }
    }
    private static func issue(_ error: any Error) -> DownloadIssue {
        switch error {
        case is CancellationError: return .cancelled
        case let issue as DownloadIssue: return issue
        case WiFiTransferFailure.sizeMismatch: return .invalidSize
        case WiFiTransferFailure.truncated, WiFiTransferFailure.disconnected: return .missingCompletion
        // Not the card's framing or order. Extra data in valid order stays invalidTransfer.
        case WiFiTransferFailure.unexpectedFrame, is ProtocolFailure: return .unexpectedReply
        default: return .invalidTransfer
        }
    }
}
