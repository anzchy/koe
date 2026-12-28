import Foundation
import Testing
import KoeProtocol

@Suite struct FrameTests {
    // Independently constructed P0 vector, not encoded by the implementation under test.
    static let empty = Data([0xfc,0xfc,0xfc,0xfc,0x43,0,0,0,0x2c,0x1d,0x0d,0x08])

    @Test func splitAndCoalescedFramesKeepTheirMeaning() throws {
        var decoder = FrameDecoder()
        var frames: [Frame] = []
        for byte in Self.empty + Self.empty { frames += try decoder.append(Data([byte])) }
        try decoder.finish()
        #expect(frames == [Frame(command: 0x43), Frame(command: 0x43)])
    }
}

@Suite struct FrameRejectionTests {
    @Test func crcMatchesIndependentIEEECheckVector() {
        #expect(CRC32.checksum(Array("123456789".utf8)) == 0xcbf43926)
    }

    @Test func encodingMatchesIndependentP0Frame() throws {
        #expect(try Frame(command: 0x43).encoded() == FrameTests.empty)
    }

    @Test func badCRCIsTerminal() throws {
        var decoder = FrameDecoder()
        var corrupt = FrameTests.empty
        corrupt[corrupt.count - 1] ^= 1
        #expect(throws: ProtocolFailure.badCRC) { try decoder.append(corrupt) }
        #expect(throws: ProtocolFailure.badCRC) { try decoder.append(FrameTests.empty) }
        #expect(throws: ProtocolFailure.badCRC) { try decoder.finish() }
    }

    @Test(arguments: [1, 3, 4, 7, 8, 11])
    func truncatedFramesAreNeverAccepted(length: Int) throws {
        var decoder = FrameDecoder()
        _ = try decoder.append(Data(FrameTests.empty.prefix(length)))
        #expect(throws: ProtocolFailure.truncated) { try decoder.finish() }
    }

    @Test func rejectsWrongMagicAndOversizedLengthBeforePayload() {
        var badMagic = FrameDecoder()
        #expect(throws: ProtocolFailure.malformedFrame) { try badMagic.append(Data([0,0,0,0])) }
        var oversized = FrameDecoder()
        #expect(throws: ProtocolFailure.oversizedBody) {
            try oversized.append(Data([0xfc,0xfc,0xfc,0xfc,0x43,0,1,32]))
        }
    }

    @Test func bodyLimitIsInclusive() throws {
        for size in [8191, 8192] {
            let frame = Frame(command: 0x43, body: Data(repeating: 32, count: size))
            var decoder = FrameDecoder()
            #expect(try decoder.append(frame.encoded()) == [frame])
            try decoder.finish()
        }
        #expect(throws: ProtocolFailure.oversizedBody) {
            try Frame(command: 0x43, body: Data(repeating: 32, count: 8193)).encoded()
        }
    }

    @Test func completeFrameDoesNotHideTrailingTruncation() throws {
        var decoder = FrameDecoder()
        #expect(try decoder.append(FrameTests.empty + Data([0xfc])) == [Frame(command: 0x43)])
        #expect(throws: ProtocolFailure.truncated) { try decoder.finish() }
    }
}
