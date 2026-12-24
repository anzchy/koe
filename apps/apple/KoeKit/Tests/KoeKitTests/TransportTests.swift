import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeTestSupport

@Suite struct TransportTests {
    @Test func explicitlyNotSentNeverAutomaticallyRetries() async throws {
        let wire = TransportStub(outcome: .notSent)
        let channel = SafeCommandChannel(transport: wire)
        #expect(try await channel.send(id: UUID(), command: 0x42) == .notSent)
        #expect(await wire.capturedWrites().count == 1)
    }

    @Test func sentTokenCannotBeReplayed() async throws {
        let wire = TransportStub()
        let channel = SafeCommandChannel(transport: wire)
        let id = UUID()
        _ = try await channel.send(id: id, command: 0x42)
        await #expect(throws: TransportFailure.alreadyAttempted) { try await channel.send(id: id, command: 0x42) }
        #expect(await wire.capturedWrites().count == 1)
    }

    @Test func querySendsCheckedFrameAndCannotTreatTimeoutAsEmptyCard() async throws {
        let wire = TransportStub(notifications: [FrameTests.empty])
        let entries = try await OfflineListQuery.read(channel: SafeCommandChannel(transport: wire), independentCount: 0)
        #expect(entries.isEmpty)
        let writes = await wire.capturedWrites()
        #expect(writes.count == 1)
        var decoder = FrameDecoder()
        #expect(try decoder.append(writes[0]) == [Frame(command: 0x43, body: Data([1,0,0,0,5,0,0,0]))])
        let silent = TransportStub()
        await #expect(throws: ProtocolFailure.timeout) {
            try await OfflineListQuery.read(channel: SafeCommandChannel(transport: silent), independentCount: 0)
        }
    }

    @Test func unansweredWindowHasRealDeadline() async throws {
        let channel = SafeCommandChannel(transport: SleepingWire())
        await #expect(throws: ProtocolFailure.timeout) {
            try await OfflineListQuery.read(channel: channel, independentCount: 0, timeout: .milliseconds(5))
        }
    }

    @Test func throwingWriteMeansUnknownAndCannotBeRetried() async throws {
        let channel = SafeCommandChannel(transport: ThrowingWire())
        #expect(try await channel.send(id: UUID(), command: 0x42) == .unknown)
        await #expect(throws: TransportFailure.unresolvedSend) { try await channel.send(id: UUID(), command: 0x42) }
    }
}

private struct SleepingWire: ByteTransport {
    func write(_ bytes: Data) async throws -> SendOutcome { .sent }
    func readWindow() async throws -> [Data] {
        try await ContinuousClock().sleep(for: .seconds(30))
        return []
    }
}
private struct ThrowingWire: ByteTransport {
    func write(_ bytes: Data) async throws -> SendOutcome { throw ProtocolFailure.timeout }
    func readWindow() async throws -> [Data] { [] }
}
