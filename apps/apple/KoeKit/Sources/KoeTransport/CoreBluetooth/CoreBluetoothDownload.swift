import Foundation
import KoeProtocol

// Narrow capability: this cannot encode arbitrary control, time, delete or upload.
// The authenticated session owner supplies the freshly verified SN and epoch.
public struct BluetoothDownloadRequest: Equatable, Sendable {
    public let generation: UUID
    public let attempt: UUID
    public let verifiedSerial: String
    public let originalName: String
    public let byteCount: UInt64
    public init(generation: UUID, attempt: UUID, verifiedSerial: String, originalName: String, byteCount: UInt64) throws {
        guard !verifiedSerial.isEmpty, verifiedSerial.utf8.count <= 128,
              verifiedSerial.utf8.allSatisfy({ (32...126).contains($0) }), byteCount > 0, byteCount <= ReceiveLimits.maximumFileBytes else { throw TransportFailure.invalidRequest }
        let check = try Frame(command: 0x43, body: Data("1,\(originalName),20000101000000,\(byteCount);".utf8)).encoded()
        guard try ListResponse.decode(notifications: [check], independentCount: 1).first?.originalName == originalName else { throw TransportFailure.invalidRequest }
        self.generation = generation; self.attempt = attempt; self.verifiedSerial = verifiedSerial
        self.originalName = originalName; self.byteCount = byteCount
    }
    public func encoded() throws -> Data {
        try Frame(command: 0x0145, body: Data(repeating: 0, count: 4) + Data(originalName.utf8)).encoded()
    }
}
public enum BluetoothDownloadEvent: Sendable {
    case packet(generation: UUID, attempt: UUID, bytes: Data)
    case windowEnded(generation: UUID, attempt: UUID)
}
public struct BluetoothDownloadStart: Sendable {
    public let outcome: SendOutcome
    public let events: AsyncThrowingStream<BluetoothDownloadEvent, Error>
    public init(outcome: SendOutcome, events: AsyncThrowingStream<BluetoothDownloadEvent, Error>) { self.outcome = outcome; self.events = events }
}
// Transport framing only; file coverage, Ogg and content verification stay in KoeDownload.
public struct BluetoothDownloadReceiver: Sendable {
    let request: BluetoothDownloadRequest
    public private(set) var completed = false // validated terminal frame observed
    private var decoder: FrameDecoder
    private var pushFrames: Int
    private var pushBodyBytes: Int
    private var declared = false
    private var failure: (any Error)?
    public init(request: BluetoothDownloadRequest) {
        self.init(request: request, decoder: FrameDecoder(), pushFrames: 0, pushBodyBytes: 0)
    }
    init(request: BluetoothDownloadRequest, decoder: FrameDecoder, pushFrames: Int, pushBodyBytes: Int) {
        self.request = request; self.decoder = decoder; self.pushFrames = pushFrames; self.pushBodyBytes = pushBodyBytes
    }
    public mutating func append(_ packet: BluetoothPacket) throws -> [Data] {
        if let failure { throw failure }
        do {
            guard packet.generation == request.generation else { throw BluetoothFailure.staleGeneration }
            var forwarded: [Data] = []
            for offset in stride(from: 0, to: packet.bytes.count, by: 512) {
                let start = packet.bytes.index(packet.bytes.startIndex, offsetBy: offset)
                let end = packet.bytes.index(start, offsetBy: min(512, packet.bytes.count - offset))
                for frame in try decoder.append(Data(packet.bytes[start..<end])) {
                    if frame.command == 0x0140 || frame.command == 0x0150 {
                        pushFrames += 1; pushBodyBytes += frame.body.count
                        guard pushFrames <= ReceiveLimits.maximumWindowFrames, pushBodyBytes <= ReceiveLimits.maximumWindowBodyBytes else { throw BluetoothFailure.responseLimit }
                        continue
                    }
                    guard !completed else { throw BluetoothFailure.unexpectedResponse }
                    let bytes = Array(frame.body)
                    func word() -> UInt64 { (0..<4).reduce(0) { $0 | UInt64(bytes[$1]) << ($1 * 8) } }
                    switch frame.command {
                    case 0x0245:
                        guard !declared, bytes.count == 4, word() == request.byteCount else { throw BluetoothFailure.unexpectedResponse }
                        declared = true
                    case 0x0345:
                        guard declared, bytes.count > 4, word() <= request.byteCount, word() >= UInt64(bytes.count - 4) else { throw BluetoothFailure.unexpectedResponse }
                    case 0x0445:
                        guard declared, bytes.count == 4, word() == request.byteCount else { throw BluetoothFailure.unexpectedResponse }
                        completed = true
                    default: throw BluetoothFailure.unexpectedResponse
                    }
                    forwarded.append(try frame.encoded())
                }
            }
            return forwarded
        } catch { failure = error; throw error }
    }
    public mutating func finishAtPhysicalBarrier() throws {
        if let failure { throw failure }
        do {
            try decoder.finish()
            guard completed else { throw BluetoothFailure.incompleteWindow }
        } catch { failure = error; throw error }
    }
}
