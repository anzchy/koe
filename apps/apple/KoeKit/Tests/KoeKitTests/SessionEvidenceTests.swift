import Foundation
import Testing
import KoeSession

@Suite struct SessionEvidenceTests {
    static let prefix = Data([0x11,0x22,0x33,0x44,0x55,0x66])
    static func card(version: [UInt8] = [2,5], reserved: Int = 3, name: String? = "Get-Synthetic") -> AdvertisedCard {
        AdvertisedCard(name: name, companyID: 0x544a, manufacturerData: prefix + Data(repeating: 0, count: reserved) + Data(version))
    }
    static func information(_ card: AdvertisedCard) -> Data {
        let payload = card.manufacturerData!
        return Data([0x81]) + payload + Data([3]) + Data(repeating: 0, count: 14-payload.count)
    }
    @Test func completeElevenByte025EvidenceHasIndependentNormalControl() throws {
        let card = Self.card()
        #expect(try DeviceEvidenceValidator.advertisement(card, adapterKind: .device) == .authenticated025)
        try DeviceEvidenceValidator.information(Self.information(card), matches: card)
    }
}

@Suite struct SessionIdentityEvidenceTests {
    @Test func serialIsLogical82ASCIIWithZeroPaddingNotPlatformToken() throws {
        let frame = Data([0x82]) + Data("SYNTHETIC-01".utf8) + Data(repeating: 0, count: 3)
        #expect(try DeviceEvidenceValidator.serial(frame) == "SYNTHETIC-01")
    }
    @Test func firmwareAndIdentityContradictionsAndUnknownLayoutsAreRejected() throws {
        let valid = SessionEvidenceTests.card()
        for length in [0,9,12] {
            let unknown = AdvertisedCard(name: "Get-Synthetic", companyID: 0x544a, manufacturerData: Data(repeating: 0, count: length))
            #expect(throws: ConnectionIssue.unverifiedFirmware) { try DeviceEvidenceValidator.advertisement(unknown, adapterKind: .device) }
        }
        var wrongIdentity = SessionEvidenceTests.information(valid); wrongIdentity[1] ^= 1
        #expect(throws: ConnectionIssue.identityConflict) { try DeviceEvidenceValidator.information(wrongIdentity, matches: valid) }
        var wrongVersion = SessionEvidenceTests.information(valid); wrongVersion[11] = 7
        #expect(throws: ConnectionIssue.firmwareConflict) { try DeviceEvidenceValidator.information(wrongVersion, matches: valid) }
        let statusAfterVersion = AdvertisedCard(name: "Get-Synthetic", companyID: 0x544a,
            manufacturerData: SessionEvidenceTests.prefix + Data([0,0,2,5,3]))
        #expect(throws: ConnectionIssue.unverifiedFirmware) { try DeviceEvidenceValidator.advertisement(statusAfterVersion, adapterKind: .device) }
        let otherCompany = AdvertisedCard(name: valid.name, companyID: 1, manufacturerData: valid.manufacturerData)
        #expect(throws: ConnectionIssue.unverifiedFirmware) { try DeviceEvidenceValidator.advertisement(otherCompany, adapterKind: .device) }
        let old = SessionEvidenceTests.card(version: [1,8], reserved: 2)
        #expect(throws: ConnectionIssue.unverifiedFirmware) { try DeviceEvidenceValidator.advertisement(old, adapterKind: .device) }
        #expect(try DeviceEvidenceValidator.advertisement(old, adapterKind: .synthetic) == .synthetic018)
    }
}

@Suite struct SessionSerialValidationTests {
    @Test func serialFramingEmptyAndMalformedASCIIAreRejected() {
        #expect(throws: ConnectionIssue.invalidReply) { try DeviceEvidenceValidator.serial(Data([0x82])) }
        #expect(throws: ConnectionIssue.missingSerial) { try DeviceEvidenceValidator.serial(Data([0x82]) + Data(repeating: 0, count: 15)) }
        let payloads: [[UInt8]] = [[65,0,66], [65,32,66], [65,255,66]]
        for payload in payloads {
            let frame = Data([0x82]) + Data(payload) + Data(repeating: 0, count: 15-payload.count)
            #expect(throws: ConnectionIssue.invalidSerial) { try DeviceEvidenceValidator.serial(frame) }
        }
    }
}
