import Foundation

public enum ProtocolFailure: Error, Equatable, Sendable {
    case malformedFrame, oversizedBody, badCRC, truncated, invalidList, unknownCount, incompleteList, timeout
}

public struct Frame: Equatable, Sendable {
    public let command: UInt16
    public let body: Data
    public init(command: UInt16, body: Data = Data()) { self.command = command; self.body = body }

    public func encoded() throws -> Data {
        guard body.count <= FrameDecoder.maximumBodyBytes else { throw ProtocolFailure.oversizedBody }
        var bytes: [UInt8] = [0xfc, 0xfc, 0xfc, 0xfc,
            UInt8(truncatingIfNeeded: command), UInt8(truncatingIfNeeded: command >> 8),
            UInt8(truncatingIfNeeded: body.count), UInt8(truncatingIfNeeded: body.count >> 8)]
        bytes += body
        let crc = CRC32.checksum(bytes)
        bytes += (0..<4).map { UInt8(truncatingIfNeeded: crc >> ($0 * 8)) }
        return Data(bytes)
    }
}

// IEEE CRC-32, a transport checksum; not a cryptographic authentication primitive.
public enum CRC32 {
    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc = UInt32.max
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
        }
        return crc ^ UInt32.max
    }
}

public struct FrameDecoder: Sendable {
    public static let maximumBodyBytes = 8192
    private var buffer: [UInt8] = []
    private var failure: ProtocolFailure?
    public init() {}
    public var hasPartialFrame: Bool { !buffer.isEmpty }

    public mutating func append(_ bytes: Data) throws -> [Frame] {
        if let failure { throw failure }
        var frames: [Frame] = []
        do {
            // Consume incrementally so even a huge/coalesced notification cannot enlarge
            // the buffered partial frame beyond the checked body limit plus header/CRC.
            for byte in bytes {
                buffer.append(byte)
                if buffer.count <= 4 && byte != 0xfc { throw ProtocolFailure.malformedFrame }
                guard buffer.count >= 8 else { continue }
                let size = Int(buffer[6]) | Int(buffer[7]) << 8
                guard size <= Self.maximumBodyBytes else { throw ProtocolFailure.oversizedBody }
                guard buffer.count == size + 12 else { continue }
                let end = size + 8
                let expected = (0..<4).reduce(UInt32(0)) { $0 | UInt32(buffer[end + $1]) << ($1 * 8) }
                guard CRC32.checksum(Array(buffer[..<end])) == expected else { throw ProtocolFailure.badCRC }
                frames.append(Frame(command: UInt16(buffer[4]) | UInt16(buffer[5]) << 8,
                                    body: Data(buffer[8..<end])))
                buffer.removeAll(keepingCapacity: true)
            }
            return frames
        } catch let error as ProtocolFailure {
            failure = error
            throw error
        }
    }

    public mutating func finish() throws {
        if let failure { throw failure }
        if !buffer.isEmpty { failure = .truncated; throw ProtocolFailure.truncated }
    }
}
