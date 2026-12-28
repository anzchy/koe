import Foundation
import Testing
@testable import KoeTransport

private actor SubmissionTrace {
    var events: [String] = []
    func append(_ value: String) { events.append(value) }
    func values() -> [String] { events }
}
private struct OldSubmissionConnection: BluetoothConnection {
    let generation = UUID()
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .notSent }
    func readAuthentication() throws -> BluetoothPacket { throw BluetoothFailure.disconnected }
    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] { throw BluetoothFailure.disconnected }
    func download(_ request: BluetoothDownloadRequest) -> BluetoothDownloadStart {
        BluetoothDownloadStart(outcome: .sent, events: AsyncThrowingStream { $0.finish() })
    }
    func notices() -> AsyncStream<BluetoothNotice> { AsyncStream { $0.finish() } }
    func close() {}
}
private struct MarkedSubmissionConnection: BluetoothConnection {
    let generation = UUID()
    let trace: SubmissionTrace
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .notSent }
    func readAuthentication() throws -> BluetoothPacket { throw BluetoothFailure.disconnected }
    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] { throw BluetoothFailure.disconnected }
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart {
        _ = try request.encoded()
        guard request.generation == generation else { throw BluetoothFailure.staleGeneration }
        await trace.append("write"); await onSubmitted(ContinuousClock.now)
        return BluetoothDownloadStart(outcome: .sent, events: AsyncThrowingStream { $0.finish() })
    }
    func notices() -> AsyncStream<BluetoothNotice> { AsyncStream { $0.finish() } }
    func close() {}
}
@Suite struct NativeSubmissionTimingTests {
    @Test func oldTransportDoesNotInventSubmissionEvidence() async throws {
        let old = OldSubmissionConnection(), trace = SubmissionTrace()
        let request = try BluetoothDownloadRequest(generation: old.generation, attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "synthetic", byteCount: 73)
        _ = try await old.download(request, onSubmitted: { _ in await trace.append("marker") })
        #expect(await trace.values().isEmpty)
    }
    @Test func markerFollowsSubmissionAndValidationFailureCannotMark() async throws {
        let trace = SubmissionTrace(), connection = MarkedSubmissionConnection(trace: SubmissionTrace())
        let request = try BluetoothDownloadRequest(generation: connection.generation, attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "synthetic", byteCount: 73)
        _ = try await connection.download(request, onSubmitted: { _ in await connection.trace.append("marker") })
        #expect(await connection.trace.values() == ["write","marker"])
        let stale = try BluetoothDownloadRequest(generation: UUID(), attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: "synthetic", byteCount: 73)
        await #expect(throws: BluetoothFailure.staleGeneration) { try await connection.download(stale, onSubmitted: { _ in await trace.append("bad-marker") }) }
        #expect(await trace.values().isEmpty)
    }
}
