import Foundation
import KoeProtocol

public enum SendOutcome: Equatable, Sendable { case notSent, sent, unknown }
public enum TransportFailure: Error, Equatable, Sendable {
    case forbiddenCommand, invalidRequest, alreadyAttempted, unresolvedSend, busy, unconfirmedSend
}

// A platform adapter implements bytes only. App/session callers use SafeCommandChannel.
// readWindow returns the complete response window, including late error frames;
// adapters must cooperate with task cancellation. It must not stop at the first list frame.
public protocol ByteTransport: Sendable {
    func write(_ bytes: Data) async throws -> SendOutcome
    func readWindow() async throws -> [Data]
}

public enum ReadOnlyCommandPolicy {
    // #11 only: storage/status reads and a bounded list request. Authentication,
    // downloads and all write operations remain unavailable, not guessed from opcodes.
    public static func validate(command: UInt16, body: Data) throws {
        switch command {
        case 0x0042, 0x0050:
            guard body.isEmpty else { throw TransportFailure.invalidRequest }
        case 0x0043:
            let bytes = Array(body)
            guard bytes.count == 8 else { throw TransportFailure.invalidRequest }
            func u32(_ at: Int) -> UInt32 {
                (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << ($1 * 8) }
            }
            // The two LE UInt32 values are inclusive start/end indices, not
            // start/count. Order and bounds are checked before widened arithmetic.
            let start = u32(0), end = u32(4)
            guard start >= 1, end >= start,
                  end <= UInt32(ReceiveLimits.maximumListCount),
                  UInt64(end) - UInt64(start) + 1 <= 5 else {
                throw TransportFailure.invalidRequest
            }
        default: throw TransportFailure.forbiddenCommand
        }
    }
}

public actor SafeCommandChannel {
    private let transport: any ByteTransport
    private var attempted: Set<UUID> = []
    private var unresolved = false
    private var inFlight = false
    public init(transport: any ByteTransport) { self.transport = transport }

    // No automatic retry loop. An unknown (or throwing) write may have reached the
    // device; this channel is then sealed. Explicitly-not-sent calls may be retried
    // only by a caller's new invocation. Tokens prevent replay of known-sent requests.
    public func send(id: UUID, command: UInt16, body: Data = Data()) async throws -> SendOutcome {
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        guard !unresolved else { throw TransportFailure.unresolvedSend }
        guard !inFlight else { throw TransportFailure.busy }
        guard !attempted.contains(id) else { throw TransportFailure.alreadyAttempted }
        let bytes = try Frame(command: command, body: body).encoded()
        attempted.insert(id)
        inFlight = true
        defer { inFlight = false }
        let outcome: SendOutcome
        do { outcome = try await transport.write(bytes) }
        catch { unresolved = true; return .unknown }
        switch outcome {
        case .unknown: unresolved = true
        case .notSent: attempted.remove(id)
        case .sent: break
        }
        return outcome
    }

    public func responseWindow(timeout: Duration) async throws -> [Data] {
        guard !unresolved else { throw TransportFailure.unresolvedSend }
        guard timeout > .zero else { throw ProtocolFailure.timeout }
        let transport = self.transport
        return try await withThrowingTaskGroup(of: [Data].self) { group in
            group.addTask { try await transport.readWindow() }
            group.addTask {
                try await ContinuousClock().sleep(for: timeout)
                throw ProtocolFailure.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw ProtocolFailure.timeout }
            return result
        }
    }
}

public enum OfflineListQuery {
    public static func read(channel: SafeCommandChannel, independentCount: Int?,
                            timeout: Duration = .seconds(10)) async throws -> [RecordingEntry] {
        let outcome = try await channel.send(id: UUID(), command: 0x0043,
                                            body: Data([1,0,0,0,5,0,0,0]))
        guard outcome == .sent else { throw TransportFailure.unconfirmedSend }
        return try ListResponse.decode(notifications: await channel.responseWindow(timeout: timeout),
                                       independentCount: independentCount)
    }
}
