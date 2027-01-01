import Foundation
import Testing
import KoeProtocol
@testable import KoeTransport

@Suite struct WiFiFrameTests {
    @Test func requestMatchesTheCapturedLayoutAndAlwaysStartsAtZero() throws {
        let bytes = WiFiFileRequest.encoded(try wifiFile(name: "a.ogg", size: 73))
        #expect(bytes == Data([0xfc, 0xfc, 0xfc, 0xfc, 1, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0]) + Data("a.ogg".utf8))
    }
    @Test(arguments: [1, 7, 16, 8191, 100_000])
    func framesSurviveAnySplit(step: Int) throws {
        let body = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0) }), wire = wifiWire(body)
        var decoder = WiFiFrameDecoder(), frames: [WiFiFrame] = []
        for start in stride(from: 0, to: wire.count, by: step) { frames += try decoder.append(Data(wire.dropFirst(start).prefix(step))) }
        try decoder.finish()
        var expected: [WiFiFrame] = [.size(20_000)]
        expected += wifiBlocks(body).map { WiFiFrame.data($0) }
        expected.append(.done)
        #expect(frames == expected)
    }
    @Test func malformedHeadersAreRefusedBeforeTheirBodyIsRead() throws {
        let cases: [(Data, ProtocolFailure)] = [
            (Data([0xfc, 0xfc, 0]), .malformedFrame),
            (wifiFrame(3, length: 8193), .oversizedBody),
            (wifiFrame(3, length: UInt32.max), .oversizedBody),
            (wifiFrame(3), .malformedFrame), // an empty block makes no progress
            (wifiFrame(2, length: 5), .malformedFrame),
            (wifiFrame(5, length: 1), .malformedFrame),
            (wifiFrame(1, Data("x".utf8)), .malformedFrame), // a request is never a reply
            (wifiFrame(4), .malformedFrame),
            (wifiFrame(3, Data([1]), argument: 9), .malformedFrame)
        ]
        for (bytes, failure) in cases {
            var decoder = WiFiFrameDecoder()
            #expect(throws: failure) { try decoder.append(bytes) }
            #expect(throws: failure) { try decoder.append(wifiFrame(5)) } // stays failed
        }
        var partial = WiFiFrameDecoder()
        #expect(try partial.append(wifiFrame(3, Data([1]), length: 2)).isEmpty)
        #expect(throws: ProtocolFailure.truncated) { try partial.finish() }
    }

    @Test func receiverRestatesTheFileInTheExistingDownloadFrames() throws {
        let body = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        var receiver = WiFiDownloadReceiver(request: try wifiFile(size: 20_000))
        let wire = try receiver.append(wifiWire(body))
        #expect(receiver.completed)
        var decoder = FrameDecoder(), rebuilt = Data()
        let frames = try decoder.append(wire)
        try decoder.finish()
        #expect(frames.first == Frame(command: 0x0245, body: wifiWord(20_000)))
        #expect(frames.last == Frame(command: 0x0445, body: wifiWord(20_000)))
        for frame in frames.dropFirst().dropLast() {
            #expect(frame.command == 0x0345)
            rebuilt += frame.body.dropFirst(4)
            #expect(Data(frame.body.prefix(4)) == wifiWord(UInt32(rebuilt.count)))
        }
        #expect(rebuilt == body)
    }
    @Test func wrongSizeOrderTruncationAndExtraDataAreRefused() throws {
        let size = wifiFrame(2, wifiWord(4)), data = wifiFrame(3, Data([1, 2, 3, 4])), done = wifiFrame(5)
        let cases: [(Data, WiFiTransferFailure)] = [
            (wifiFrame(2, wifiWord(5)), .sizeMismatch),
            (wifiFrame(2, wifiWord(0)), .sizeMismatch), // the card's "no such file"
            (data, .unexpectedFrame),
            (done, .unexpectedFrame),
            (size + size, .unexpectedFrame),
            (size + wifiFrame(3, Data([1, 2, 3])) + done, .truncated),
            (size + wifiFrame(3, Data([1, 2, 3, 4, 5])), .trailingData),
            (size + data + data, .trailingData),
            (size + data + done + data, .trailingData),
            (size + data + done + Data([0xfc]), .trailingData)
        ]
        for (bytes, failure) in cases {
            var receiver = WiFiDownloadReceiver(request: try wifiFile(size: 4))
            #expect(throws: failure) { try receiver.append(bytes) }
            #expect(throws: failure) { try receiver.append(Data()) }
        }
        var late = WiFiDownloadReceiver(request: try wifiFile(size: 4))
        _ = try late.append(size + data + done)
        #expect(throws: WiFiTransferFailure.trailingData) { try late.append(Data([0])) }
    }

    // How the network cuts the bytes must not change what is reported.
    @Test(arguments: [1, 5, 16, 1000])
    func badBytesAreJudgedTheSameHoweverTheyArrive(step: Int) throws {
        let size = wifiFrame(2, wifiWord(4)), data = wifiFrame(3, Data([1, 2, 3, 4])), done = wifiFrame(5), zeros = Data(count: 16)
        let cases: [(bytes: Data, declared: Bool, trailing: Bool)] = [
            (zeros, false, false), (size + zeros, true, false), (size + data + zeros, true, false),
            (size + data + done + zeros, true, true), (size + data + done + wifiFrame(3, length: 9000), true, true)
        ]
        for (bytes, declared, trailing) in cases {
            var receiver = WiFiDownloadReceiver(request: try wifiFile(size: 4)), failure: (any Error)?
            for start in stride(from: 0, to: bytes.count, by: step) where failure == nil {
                do { _ = try receiver.append(Data(bytes.dropFirst(start).prefix(step))) } catch { failure = error }
            }
            #expect(receiver.declared == declared)
            if trailing { #expect(failure as? WiFiTransferFailure == .trailingData) }
            else { #expect(failure as? ProtocolFailure == .malformedFrame) }
        }
    }

    @Test func onlyLiteralLocalAddressesAreAcceptedAndNeverPrinted() throws {
        for address in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.9.9", "169.254.1.1"] {
            _ = try WiFiEndpoint(address: address, port: 9)
        }
        for address in ["8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.0.1", "0.0.0.0", "255.255.255.255", "localhost",
                        "card.example", "127.1", "127.0.0.01", "127.0.0.1 ", "127.0.0.1.1", "", "::1"] {
            #expect(throws: WiFiTransferFailure.invalidEndpoint) { try WiFiEndpoint(address: address, port: 9) }
        }
        #expect(throws: WiFiTransferFailure.invalidEndpoint) { try WiFiEndpoint(address: "127.0.0.1", port: 0) }
        let endpoint = try WiFiEndpoint(address: "10.11.12.13", port: 4321)
        var dumped = ""; dump(endpoint, to: &dumped)
        for text in ["\(endpoint)", String(reflecting: endpoint), dumped] {
            #expect(!text.contains("10.11") && !text.contains("4321"))
        }
    }
}
