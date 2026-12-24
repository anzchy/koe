import Foundation
import KoeTransport
#if canImport(CommonCrypto)
import CommonCrypto
#endif

public enum SessionBlockCipher {
    public static func encrypt(_ block: Data, key: Data) throws -> Data { try transform(block, key: key, encrypting: true) }
    public static func decrypt(_ block: Data, key: Data) throws -> Data { try transform(block, key: key, encrypting: false) }
    private static func transform(_ block: Data, key: Data, encrypting: Bool) throws -> Data {
        guard block.count == 16 else { throw ConnectionIssue.invalidReply }
        guard key.count == 16 else { throw ConnectionIssue.invalidCredential }
        #if canImport(CommonCrypto)
        var output = Data(count: 16)
        var written = 0
        let status = output.withUnsafeMutableBytes { target in
            block.withUnsafeBytes { input in
                key.withUnsafeBytes { material in
                    CCCrypt(CCOperation(encrypting ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), material.baseAddress, kCCKeySizeAES128, nil,
                            input.baseAddress, 16, target.baseAddress, 16, &written)
                }
            }
        }
        guard status == kCCSuccess, written == 16 else { throw ConnectionIssue.cryptoUnavailable }
        return output
        #else
        throw ConnectionIssue.cryptoUnavailable
        #endif
    }
}

public enum SessionAuthenticationMessages {
    public static func proof(nonce: Data, deviceKey: Data, transaction: UInt8) throws -> Data {
        guard nonce.count == 12 else { throw ConnectionIssue.invalidReply }
        let block = Data([0xa1, 1, transaction]) + nonce + Data([0])
        return Data(try SessionBlockCipher.encrypt(block, key: deviceKey).prefix(12))
    }
    public static func challenge(_ reply: Data, transaction: UInt8) throws -> Data {
        guard reply.count == 16 else { throw ConnectionIssue.invalidReply }
        let bytes = Array(reply)
        guard bytes[0] == 0xc2, bytes[1] == transaction,
              bytes[2] == 0, bytes[15] == 0 else { throw ConnectionIssue.invalidReply }
        return Data(bytes[3..<15])
    }
    public static func completion(_ reply: Data, transaction: UInt8) throws {
        guard reply.count == 16 else { throw ConnectionIssue.invalidReply }
        let bytes = Array(reply)
        guard bytes[0] == 0xc3, bytes[1] == transaction else { throw ConnectionIssue.invalidReply }
        if bytes[2] == 7 {
            guard bytes[3...].allSatisfy({ $0 == 0 }) else { throw ConnectionIssue.invalidReply }
            throw ConnectionIssue.authenticationRejected
        }
        guard bytes[2] == 0, bytes[3] == 1, bytes[4...].allSatisfy({ $0 == 0 }) else { throw ConnectionIssue.invalidReply }
    }
}

// Normal established 0.2.5 exchange only. No credential discovery or logging.
public enum SessionAuthenticator {
    public static func authenticate(card: AdvertisedCard, link: any SessionLink, keys: SessionKeyMaterial,
                                    expectedIdentity: IdentityEvidence? = nil) async throws -> IdentityEvidence {
        guard try DeviceEvidenceValidator.advertisement(card, adapterKind: .device) == .authenticated025 else {
            throw ConnectionIssue.unverifiedFirmware
        }
        let transaction: UInt8 = 1
        let information = try await exchange(Data([1]) + Data(repeating: 0, count: 15), link: link, keys: keys)
        try DeviceEvidenceValidator.information(information, matches: card)
        let serial = try DeviceEvidenceValidator.serial(await exchange(Data([2]) + Data(repeating: 0, count: 15), link: link, keys: keys))
        let identity = IdentityEvidence.verifiedSerial(serial)
        if let expectedIdentity, expectedIdentity != identity { throw ConnectionIssue.identityChanged }
        let challenge = try await exchange(Data([0x42,transaction]) + Data(repeating: 0, count: 14), link: link, keys: keys)
        let nonce = try SessionAuthenticationMessages.challenge(challenge, transaction: transaction)
        let proof = try SessionAuthenticationMessages.proof(nonce: nonce, deviceKey: keys.deviceBytes, transaction: transaction)
        let completion = try await exchange(Data([0x43,transaction]) + proof + Data(repeating: 0, count: 2), link: link, keys: keys)
        try SessionAuthenticationMessages.completion(completion, transaction: transaction)
        try Task.checkCancellation()
        return identity
    }
    private static func exchange(_ logical: Data, link: any SessionLink, keys: SessionKeyMaterial) async throws -> Data {
        try Task.checkCancellation()
        let encrypted = try SessionBlockCipher.encrypt(logical, key: keys.transportBytes)
        let outcome: SendOutcome
        do { outcome = try await link.writeAuthentication(encrypted, request: UUID()) }
        catch { throw ConnectionIssue.sendUnknown }
        guard outcome == .sent else {
            throw outcome == .unknown ? ConnectionIssue.sendUnknown : ConnectionIssue.authenticationNotSent
        }
        try Task.checkCancellation()
        let packet = try await link.readAuthentication()
        try Task.checkCancellation()
        guard packet.generation == link.generation else { throw ConnectionIssue.staleReply }
        return try SessionBlockCipher.decrypt(packet.bytes, key: keys.transportBytes)
    }
}
