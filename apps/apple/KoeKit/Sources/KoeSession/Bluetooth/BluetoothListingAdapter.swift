import Foundation
import KoeProtocol
import KoeTransport

// Builds and checks the two bounded list reads. The caller supplies one verified
// read-only window per request. Only a request that may end early gets a check. It accepts
// exactly the replies that the same strict decoding accepts afterwards; anything else,
// including unreadable content, waits for the whole window and fails there as before.
@_spi(CardAccess) public struct BluetoothListingAdapter: ListingAdapter {
    public typealias Read = @Sendable (ListingRequest, UInt16, Data, BluetoothWindowCheck?) async throws -> [Data]
    private let read: Read
    public init(read: @escaping Read) { self.read = read }
    public init(sessions: SessionCoordinator, connections: BluetoothConnectionAdapter) {
        self.init { request, command, body, isComplete in
            try await sessions.verify(request.session)
            let link = try await connections.link(for: request.session)
            let data = try await link.read(session: request.session, command: command, body: body, until: isComplete)
            try await sessions.verify(request.session)
            return data
        }
    }
    public func independentCount(_ request: ListingRequest) async throws -> ListingCountReply {
        var isComplete: BluetoothWindowCheck?
        if request.mayEndEarly { isComplete = { (try? Self.storageCount($0)) != nil } }
        let packets = try await read(request, 0x42, Data(), isComplete)
        return ListingCountReply(request: request, count: try Self.storageCount(packets))
    }
    private static func storageCount(_ packets: [Data]) throws -> Int {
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
        return count
    }
    public func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        var body = Data()
        for number in [request.range.lowerBound, request.range.upperBound] {
            guard (1...ReceiveLimits.maximumListCount).contains(number) else { throw TransportFailure.invalidRequest }
            for offset in 0..<4 { body.append(UInt8(truncatingIfNeeded: UInt32(number) >> (offset * 8))) }
        }
        var isComplete: BluetoothWindowCheck?
        if request.binding.mayEndEarly, let previous = request.previous {
            let range = request.range
            isComplete = { (try? ListResponse.decodeWindow(notifications: $0, range: range, previous: previous)) != nil }
        }
        let data = try await read(request.binding, 0x43, body, isComplete)
        return ListingWindowReply(request: request, notifications: data, windowEnded: true)
    }
}
