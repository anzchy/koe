import Foundation
import KoeProtocol

public struct ListVector: Decodable, Sendable {
    public let id: String
    public let count: Int?
    public let accept: Bool
    public let notifications: [String]
}

public struct DownloadVector: Decodable, Sendable {
    public let id: String
    public let notifications: [String]
    public let accept: Bool
}
public struct OggVector: Decodable, Sendable {
    public let id: String
    public let hex: String
    public let accept: Bool
}

public struct ReceiveContract: Decodable, Sendable {
    public let schema: String
    public let lists: [ListVector]
    public let downloads: [DownloadVector]
    public let ogg: [OggVector]
    public let expected_hex: String
    public let expected_sha256: String
    public static func load(from url: URL) throws -> Self {
        let contract = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard contract.schema == "koe-p0-v1", contract.lists.count == 9,
              contract.downloads.count == 36, Set(contract.downloads.map(\.id)).count == 36,
              contract.ogg.count == 8, Set(contract.ogg.map(\.id)).count == 8,
              (contract.downloads.map(\.id) + contract.ogg.map(\.id)).allSatisfy({ id in
                  !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
              }),
              Set(contract.lists.map(\.id)).count == 9,
              contract.lists.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.allSatisfy {
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
              } }) else { throw ProtocolFailure.invalidList }
        return contract
    }
}

public enum SyntheticHex {
    public static func decode(_ text: String) throws -> Data {
        let bytes = Array(text.utf8)
        guard bytes.count.isMultiple(of: 2) else { throw ProtocolFailure.malformedFrame }
        func nibble(_ byte: UInt8) throws -> UInt8 {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: throw ProtocolFailure.malformedFrame
            }
        }
        var result = Data()
        for index in stride(from: 0, to: bytes.count, by: 2) {
            result.append(try nibble(bytes[index]) << 4 | nibble(bytes[index + 1]))
        }
        return result
    }
}
