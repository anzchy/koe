import Foundation
import KoeProtocol
import KoeTransport

// Builds and checks the two bounded list reads. The caller supplies one verified
// read-only window per request.
@_spi(CardAccess) public struct BluetoothListingAdapter: ListingAdapter {
    private let read: @Sendable (ListingRequest, UInt16, Data) async throws -> [Data]
    public init(read: @escaping @Sendable (ListingRequest, UInt16, Data) async throws -> [Data]) { self.read = read }
    public init(sessions: SessionCoordinator, connections: BluetoothConnectionAdapter) {
        self.init { request, command, body in
            try await sessions.verify(request.session)
            let link = try await connections.link(for: request.session)
            let data = try await link.read(session: request.session, command: command, body: body)
            try await sessions.verify(request.session)
            return data
        }
    }
    public func independentCount(_ request: ListingRequest) async throws -> ListingCountReply {
        let packets = try await read(request, 0x42, Data())
        var decoder = FrameDecoder(), count: Int?, free: UInt32?
        for packet in packets {
            for frame in try decoder.append(packet) {
                guard frame.command == 0x42, frame.body.count == 12 else { throw ConnectionIssue.invalidReply }
                let bytes = Array(frame.body)
                func word(_ offset: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) } }
                let next = Int(word(0)), available = word(4)
                if let count, count != next { throw ListingFailure.countChanged }
                if let free, free != available { throw ListingFailure.countChanged }
                count = next; free = available
                // Last four bytes remain UNKNOWN. They never imply recording,
                // idle, corruption or permission to download.
            }
        }
        try decoder.finish()
        guard let count else { throw ListingFailure.unknownCount }
        return ListingCountReply(request: request, count: count)
    }
    public func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        var body = Data()
        for number in [request.range.lowerBound, request.range.upperBound] {
            guard (1...ReceiveLimits.maximumListCount).contains(number) else { throw TransportFailure.invalidRequest }
            for offset in 0..<4 { body.append(UInt8(truncatingIfNeeded: UInt32(number) >> (offset * 8))) }
        }
        let data = try await read(request.binding, 0x43, body)
        return ListingWindowReply(request: request, notifications: data, windowEnded: true)
    }
}
