import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeTestSupport

@Suite struct CommandSafety {
    @Test func onlyReadOnlyAllowlistCanReachWire() async throws {
        let wire = TransportStub()
        let channel = SafeCommandChannel(transport: wire)
        // Every other command, including delete, clear, upload, clock writes and unknowns,
        // must be denied; no denylist that could miss a destructive opcode.
        for value in UInt32(0)...UInt32(UInt16.max) where ![0x42,0x43,0x50].contains(value) {
            do {
                _ = try await channel.send(id: UUID(), command: UInt16(value))
                Issue.record("forbidden opcode reached wire")
                break
            } catch TransportFailure.forbiddenCommand {} // expected
        }
        #expect(await wire.capturedWrites().isEmpty)
        #expect(try await channel.send(id: UUID(), command: 0x42) == .sent)
        #expect(await wire.capturedWrites().count == 1)
    }

    @Test func malformedAllowedCommandCannotReachWire() async {
        let wire = TransportStub()
        let channel = SafeCommandChannel(transport: wire)
        await #expect(throws: TransportFailure.invalidRequest) {
            try await channel.send(id: UUID(), command: 0x42, body: Data([1]))
        }
        await #expect(throws: TransportFailure.invalidRequest) {
            try await channel.send(id: UUID(), command: 0x43)
        }
        #expect(await wire.capturedWrites().isEmpty)
    }

    @Test func unknownOutcomeBlocksSameAndNewRequestWithoutResending() async throws {
        let wire = TransportStub(outcome: .unknown)
        let channel = SafeCommandChannel(transport: wire)
        let id = UUID()
        #expect(try await channel.send(id: id, command: 0x42) == .unknown)
        for retryID in [id, UUID()] {
            await #expect(throws: TransportFailure.unresolvedSend) {
                try await channel.send(id: retryID, command: 0x42)
            }
        }
        #expect(await wire.capturedWrites().count == 1)
    }
    private static func rangeBody(_ start: UInt32, _ end: UInt32) -> Data {
        Data([start, end].flatMap { value in
            (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        })
    }

    @Test(arguments: [[UInt32(1), 5], [6, 8], [996, 1000], [1000, 1000]])
    func closedListRangesReachWireUnchanged(bounds: [UInt32]) async throws {
        let wire = TransportStub()
        let channel = SafeCommandChannel(transport: wire)
        let body = Self.rangeBody(bounds[0], bounds[1])
        #expect(try await channel.send(id: UUID(), command: 0x43, body: body) == .sent)
        #expect(try await wire.capturedWrites() == [Frame(command: 0x43, body: body).encoded()])
    }

    @Test(arguments: [[UInt32(6), 5], [10, 5], [1, 6], [997, 1001],
                      [0, 0], [0, 5], [1, 0], [UInt32.max, UInt32.max],
                      [1, UInt32.max], [UInt32.max, 1], [UInt32.max - 4, UInt32.max]])
    func invalidClosedListRangesNeverReachWire(bounds: [UInt32]) async {
        let wire = TransportStub()
        let channel = SafeCommandChannel(transport: wire)
        await #expect(throws: TransportFailure.invalidRequest) {
            try await channel.send(id: UUID(), command: 0x43, body: Self.rangeBody(bounds[0], bounds[1]))
        }
        #expect(await wire.capturedWrites().isEmpty)
    }

}
