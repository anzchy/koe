import Foundation
import Testing
import KoeSession

@Suite struct SessionAuthenticationTests {
    @Test func systemAESMatchesIndependentPublishedBlockAndSyntheticPythonProof() throws {
        let key = Data(0..<16)
        let plaintext = Data(stride(from: UInt8(0), through: 255, by: 17))
        let ciphertext = Data([0x69,0xc4,0xe0,0xd8,0x6a,0x7b,0x04,0x30,0xd8,0xcd,0xb7,0x80,0x70,0xb4,0xc5,0x5a])
        #expect(try SessionBlockCipher.encrypt(plaintext, key: key) == ciphertext)
        #expect(try SessionBlockCipher.decrypt(ciphertext, key: key) == plaintext)
        let material = Data(repeating: 0x11, count: 16)
        let expected = Data([0xd2,0x03,0xdf,0x8b,0xa3,0x49,0x06,0xbc,0x64,0xfc,0x51,0x83])
        #expect(try SessionAuthenticationMessages.proof(nonce: Data(0..<12), deviceKey: material, transaction: 1) == expected)
    }
}

@Suite struct SessionAuthenticationValidationTests {
    @Test func invalidLengthsTransactionStatusAndPaddingAreRejected() throws {
        let valid = Data([0xc2,1,0]) + Data(0..<12) + Data([0])
        #expect(try SessionAuthenticationMessages.challenge(valid, transaction: 1) == Data(0..<12))
        for offset in [0,1,2,15] {
            var bad = valid; bad[offset] ^= 1
            #expect(throws: ConnectionIssue.invalidReply) { try SessionAuthenticationMessages.challenge(bad, transaction: 1) }
        }
        #expect(throws: ConnectionIssue.invalidReply) { try SessionAuthenticationMessages.challenge(Data(valid.dropLast()), transaction: 1) }
        let success = Data([0xc3,1,0,1]) + Data(repeating: 0, count: 12)
        try SessionAuthenticationMessages.completion(success, transaction: 1)
        for offset in [0,1,2,3,15] {
            var bad = success; bad[offset] ^= 1
            #expect(throws: ConnectionIssue.invalidReply) { try SessionAuthenticationMessages.completion(bad, transaction: 1) }
        }
        #expect(throws: ConnectionIssue.invalidReply) { try SessionAuthenticationMessages.completion(Data(success.prefix(4)), transaction: 1) }
        let rejected = Data([0xc3,1,7]) + Data(repeating: 0, count: 13)
        #expect(throws: ConnectionIssue.authenticationRejected) { try SessionAuthenticationMessages.completion(rejected, transaction: 1) }
        var malformedRejection = rejected; malformedRejection[15] = 1
        #expect(throws: ConnectionIssue.invalidReply) { try SessionAuthenticationMessages.completion(malformedRejection, transaction: 1) }
    }
    @Test func invalidKeyMaterialNeverReachesCryptorAndDescriptionsAreRedacted() throws {
        #expect(throws: ConnectionIssue.invalidCredential) { try SessionKeyMaterial(device: Data(), transport: Data(repeating: 0, count: 16)) }
        #expect(throws: ConnectionIssue.invalidCredential) { try SessionBlockCipher.encrypt(Data(repeating: 0, count: 16), key: Data()) }
        #expect(throws: ConnectionIssue.invalidReply) { try SessionBlockCipher.decrypt(Data(), key: Data(repeating: 0, count: 16)) }
        #expect(throws: ConnectionIssue.invalidReply) { try SessionAuthenticationMessages.proof(nonce: Data(), deviceKey: Data(repeating: 0, count: 16), transaction: 1) }
        let keys = try sessionSyntheticKeys()
        #expect(String(describing: keys) == "<redacted session key material>")
        #expect(String(reflecting: keys) == "<redacted session key material>")
    }
}
