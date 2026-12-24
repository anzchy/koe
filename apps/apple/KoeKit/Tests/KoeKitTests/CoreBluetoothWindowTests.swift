import Foundation
import Testing
import KoeProtocol
import KoeTransport

@Suite struct CoreBluetoothWindowTests {
    @Test func responseFrameAndBodyBudgetsCannotBeBypassedByRepeatedFrames() throws {
        let generation = UUID()
        var window = try BluetoothReadWindow(generation: generation, command: 0x42, body: Data())
        let packet = BluetoothPacket(generation: generation, bytes: try Frame(command: 0x42).encoded())
        for _ in 0..<ReceiveLimits.maximumWindowFrames { try window.append(packet) }
        #expect(try window.finish(windowEnded: true).count == ReceiveLimits.maximumWindowFrames)
        #expect(throws: BluetoothFailure.responseLimit) { try window.append(packet) }
        var body = try BluetoothReadWindow(generation: generation, command: 0x42, body: Data())
        let large = BluetoothPacket(generation: generation, bytes: try Frame(command: 0x42, body: Data(repeating: 0, count: 8192)).encoded())
        for _ in 0..<4 { try body.append(large) }
        #expect(throws: BluetoothFailure.responseLimit) { try body.append(large) }
    }
    @Test func wholeWindowIncludesMultipleFramesAndCannotEndAtFirstSuccess() throws {
        let generation = UUID()
        var window = try BluetoothReadWindow(generation: generation, command: 0x43, body: Data([1,0,0,0,5,0,0,0]))
        let frame = try Frame(command: 0x43, body: Data("1,a,20260101000000,73;".utf8)).encoded()
        try window.append(BluetoothPacket(generation: generation, bytes: frame))
        #expect(throws: BluetoothFailure.incompleteWindow) { try window.finish(windowEnded: false) }
        try window.append(BluetoothPacket(generation: generation, bytes: frame))
        #expect(try window.finish(windowEnded: true).count == 2)
    }
    @Test func staleEpochLateErrorBadCRCAndTruncationReject() throws {
        let generation = UUID(), body = Data([1,0,0,0,5,0,0,0])
        let valid = try Frame(command: 0x43).encoded()
        var stale = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        #expect(throws: BluetoothFailure.staleGeneration) { try stale.append(BluetoothPacket(generation: UUID(), bytes: valid)) }
        var late = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        try late.append(BluetoothPacket(generation: generation, bytes: valid))
        #expect(throws: BluetoothFailure.unexpectedResponse) {
            try late.append(BluetoothPacket(generation: generation, bytes: Frame(command: 0x0543).encoded()))
        }
        #expect(throws: BluetoothFailure.unexpectedResponse) { try late.finish(windowEnded: true) }
        var crc = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        var damaged = valid; damaged[8] ^= 1
        #expect(throws: ProtocolFailure.badCRC) { try crc.append(BluetoothPacket(generation: generation, bytes: damaged)) }
        var truncated = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        try truncated.append(BluetoothPacket(generation: generation, bytes: valid.dropLast()))
        #expect(throws: ProtocolFailure.truncated) { try truncated.finish(windowEnded: true) }
    }
    @Test func destructiveTimeDownloadAndUnknownCommandsCannotOpenAWindow() {
        for command: UInt16 in [0x0040, 0x0044, 0x0045, 0x0046, 0xffff] {
            #expect(throws: TransportFailure.forbiddenCommand) { try BluetoothReadWindow(generation: UUID(), command: command, body: Data()) }
        }
    }
}
