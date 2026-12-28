import Foundation
import Testing
import KoeProtocol
@testable import KoeTransport

@Suite struct CoreBluetoothDownloadTests {
    @Test func standardP0CommandIsFourZeroBytesThenOriginalName() throws {
        let request = try BluetoothDownloadRequest(generation: UUID(), attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "sample.ogg", byteCount: 73)
        var decoder = FrameDecoder()
        #expect(try decoder.append(request.encoded()) == [Frame(command: 0x0145, body: Data([0,0,0,0]) + Data("sample.ogg".utf8))])
        #expect(throws: TransportFailure.forbiddenCommand) { try ReadOnlyCommandPolicy.validate(command: 0x0145, body: Data()) }
    }
    @Test func downloadReceiverIsNotAThreeSecondOrSixteenFrameControlWindow() throws {
        let request = try BluetoothDownloadRequest(generation: UUID(), attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "sample", byteCount: 100_000)
        var receiver = BluetoothDownloadReceiver(request: request)
        func frame(_ command: UInt16, _ body: Data) throws -> Data { try Frame(command: command, body: body).encoded() }
        let size = Data([0xa0,0x86,1,0])
        var frames = try receiver.append(BluetoothPacket(generation: request.generation, bytes: frame(0x0245, size)))
        for offset in stride(from: 0, to: 100_000, by: 4096) {
            let end = min(offset + 4096, 100_000)
            let encodedEnd = Data((0..<4).map { UInt8(truncatingIfNeeded: UInt32(end) >> ($0 * 8)) })
            frames += try receiver.append(BluetoothPacket(generation: request.generation, bytes: frame(0x0345, encodedEnd + Data(repeating: 65, count: end - offset))))
        }
        frames += try receiver.append(BluetoothPacket(generation: request.generation, bytes: frame(0x0445, size)))
        #expect(frames.count == 27)
        #expect(receiver.completed)
        try receiver.finishAtPhysicalBarrier()
    }
}

@Suite struct CoreBluetoothDownloadBoundaryTests {
    @Test func idlePartialPushIsPreservedAndEveryEpochStillHasOneCapability() throws {
        let epoch = UUID()
        var idle = BluetoothControlReceiver(generation: epoch)
        let push = try Frame(command: 0x0140, body: Data([7])).encoded()
        try idle.append(BluetoothPacket(generation: epoch, bytes: push.prefix(5)))
        let request = try BluetoothDownloadRequest(generation: epoch, attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "sample", byteCount: 73)
        var download = try idle.takeDownload(request)
        let size = try Frame(command: 0x0245, body: Data([73,0,0,0])).encoded()
        #expect(try download.append(BluetoothPacket(generation: epoch, bytes: Data(push.dropFirst(5)) + size)) == [size])
        #expect(throws: BluetoothFailure.busy) { try idle.beginWindow(command: 0x42, body: Data()) }
        #expect(throws: BluetoothFailure.busy) { try idle.takeDownload(request) }
    }
    @Test func stalePacketsBadCRCAndTrailingErrorsCannotProduceACompletedWindow() throws {
        let request = try BluetoothDownloadRequest(generation: UUID(), attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "sample", byteCount: 73)
        var stale = BluetoothDownloadReceiver(request: request)
        #expect(throws: BluetoothFailure.staleGeneration) { try stale.append(BluetoothPacket(generation: UUID(), bytes: Data())) }
        let size = try Frame(command: 0x0245, body: Data([73,0,0,0])).encoded()
        var corrupt = size; corrupt[8] ^= 1
        var crc = BluetoothDownloadReceiver(request: request)
        #expect(throws: ProtocolFailure.badCRC) { try crc.append(BluetoothPacket(generation: request.generation, bytes: corrupt)) }
        #expect(throws: ProtocolFailure.badCRC) { try crc.finishAtPhysicalBarrier() }
        let done = try Frame(command: 0x0445, body: Data([73,0,0,0])).encoded()
        var late = BluetoothDownloadReceiver(request: request)
        _ = try late.append(BluetoothPacket(generation: request.generation, bytes: size + done))
        #expect(throws: BluetoothFailure.unexpectedResponse) { try late.append(BluetoothPacket(generation: request.generation, bytes: Frame(command: 0x0545).encoded())) }
        #expect(throws: BluetoothFailure.unexpectedResponse) { try late.finishAtPhysicalBarrier() }
        var truncated = BluetoothDownloadReceiver(request: request)
        _ = try truncated.append(BluetoothPacket(generation: request.generation, bytes: size + done + Data([0xfc])))
        #expect(throws: ProtocolFailure.truncated) { try truncated.finishAtPhysicalBarrier() }
    }
}
