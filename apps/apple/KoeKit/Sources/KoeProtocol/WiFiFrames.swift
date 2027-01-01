import Foundation

// Wi-Fi file channel framing: magic, then type / length / argument as three
// little-endian UInt32 values, then the body. Unlike the Bluetooth control frame
// it has NO checksum, so a decoded frame proves structure only, never content.
public enum WiFiFrame: Equatable, Sendable {
    case size(UInt32)
    case data(Data)
    case done
}

public struct WiFiFrameDecoder: Sendable {
    public static let headerBytes = 16
    public static let maximumBodyBytes = 8192
    private enum Kind: Sendable { case size, data, done }
    private var buffer: [UInt8] = []
    private var header: (kind: Kind, length: Int)?
    private var failure: ProtocolFailure?
    public init() {}

    // Holds at most one header plus one checked body, whatever the card declares.
    public mutating func append(_ bytes: Data) throws -> [WiFiFrame] {
        var frames: [WiFiFrame] = []
        try append(bytes) { frames.append($0) }
        return frames
    }
    // Hands over each frame as soon as it is whole, so bad bytes later in the same
    // read cannot hide the good frames before them.
    public mutating func append(_ bytes: Data, each: (WiFiFrame) throws -> Void) throws {
        if let failure { throw failure }
        do {
            var rest = bytes[...]
            while !rest.isEmpty {
                let part = rest.prefix(Self.headerBytes + (header?.length ?? 0) - buffer.count)
                buffer.append(contentsOf: part)
                rest = rest.dropFirst(part.count)
                if header == nil {
                    guard buffer.prefix(4).allSatisfy({ $0 == 0xfc }) else { throw ProtocolFailure.malformedFrame }
                    guard buffer.count == Self.headerBytes else { continue }
                    header = try Self.parse(buffer)
                }
                guard let header, buffer.count == Self.headerBytes + header.length else { continue }
                let frame: WiFiFrame
                switch header.kind {
                case .size: frame = .size(Self.word(buffer, 16))
                case .data: frame = .data(Data(buffer[Self.headerBytes...]))
                case .done: frame = .done
                }
                self.header = nil
                buffer.removeAll(keepingCapacity: true)
                try each(frame)
            }
        } catch let error as ProtocolFailure {
            failure = error
            throw error
        }
    }

    public mutating func finish() throws {
        if let failure { throw failure }
        if !buffer.isEmpty { failure = .truncated; throw ProtocolFailure.truncated }
    }

    private static func parse(_ bytes: [UInt8]) throws -> (kind: Kind, length: Int) {
        let type = word(bytes, 4), length = word(bytes, 8), argument = word(bytes, 12)
        guard argument == 0 else { throw ProtocolFailure.malformedFrame }
        guard length <= UInt32(maximumBodyBytes) else { throw ProtocolFailure.oversizedBody }
        switch type {
        case 2 where length == 4: return (.size, 4)
        case 3 where length > 0: return (.data, Int(length))
        case 5 where length == 0: return (.done, 0)
        default: throw ProtocolFailure.malformedFrame
        }
    }
    private static func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << ($1 * 8) }
    }
}
