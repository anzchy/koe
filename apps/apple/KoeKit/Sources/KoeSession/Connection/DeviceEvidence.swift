import Foundation

public enum SupportedConnectionFirmware: String, Sendable { case authenticated025 = "0.2.5", synthetic018 = "0.1.8" }

public enum DeviceEvidenceValidator {
    public static func advertisement(_ card: AdvertisedCard, adapterKind: ConnectionAdapterKind) throws -> SupportedConnectionFirmware {
        guard card.companyID == 0x544a, let data = card.manufacturerData else { throw ConnectionIssue.unverifiedFirmware }
        guard data.count == 10 || data.count == 11 else { throw ConnectionIssue.unverifiedFirmware }
        let bytes = Array(data)
        let reserved = bytes.count - 8
        guard bytes[6..<(6+reserved)].allSatisfy({ $0 == 0 }) else { throw ConnectionIssue.unverifiedFirmware }
        if bytes.suffix(2) == [2,5] { return .authenticated025 }
        if bytes.count == 10, bytes.suffix(2) == [1,8], adapterKind == .synthetic { return .synthetic018 }
        throw ConnectionIssue.unverifiedFirmware
    }
    public static func information(_ reply: Data, matches card: AdvertisedCard) throws {
        guard let data = card.manufacturerData, data.count == 10 || data.count == 11 else { throw ConnectionIssue.unverifiedFirmware }
        guard reply.count == 16 else { throw ConnectionIssue.invalidReply }
        let bytes = Array(reply)
        guard bytes[0] == 0x81 else { throw ConnectionIssue.invalidReply }
        guard Data(bytes[1..<7]) == data.prefix(6) else { throw ConnectionIssue.identityConflict }
        guard Data(bytes[1..<(1+data.count)]) == data else { throw ConnectionIssue.firmwareConflict }
    }
    public static func serial(_ reply: Data) throws -> String {
        guard reply.count == 16 else { throw ConnectionIssue.invalidReply }
        let bytes = Array(reply)
        guard bytes[0] == 0x82 else { throw ConnectionIssue.invalidReply }
        let payload = Array(bytes.dropFirst())
        let end = payload.firstIndex(of: 0) ?? payload.count
        guard end > 0 else { throw ConnectionIssue.missingSerial }
        guard payload[..<end].allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }),
              payload[end...].allSatisfy({ $0 == 0 }),
              let value = String(bytes: payload[..<end], encoding: .ascii) else { throw ConnectionIssue.invalidSerial }
        return value
    }
}
