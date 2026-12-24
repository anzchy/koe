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
}
