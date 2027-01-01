import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeSession
@_spi(CardAccess) import KoeDownload
@testable import KoeProbeCore

actor ProbeDownloadPhysical: BluetoothConnection {
    nonisolated let generation = UUID()
    var commands: [BluetoothDownloadRequest] = []
    var closes = 0
    let channel = AsyncThrowingStream<BluetoothDownloadEvent, Error>.makeStream()
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .notSent }
    func readAuthentication() throws -> BluetoothPacket { throw BluetoothFailure.invalidAuthentication }
    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] { throw TransportFailure.forbiddenCommand }
    func download(_ request: BluetoothDownloadRequest) -> BluetoothDownloadStart { commands.append(request); return BluetoothDownloadStart(outcome: .sent, events: channel.stream) }
    func notices() -> AsyncStream<BluetoothNotice> { AsyncStream { $0.finish() } }
    func close() { closes += 1; channel.continuation.finish() }
    func send(_ event: BluetoothDownloadEvent) { channel.continuation.yield(event) }
    func finish() { channel.continuation.finish() }
}
actor ProbeDownloadConnector: ProbeNativeDownloadConnecting {
    let physical = ProbeDownloadPhysical()
    let session: SessionContext
    var valid = true
    var acquisitions = 0
    init(_ session: SessionContext) { self.session = session }
    func validate(_ authorization: ProbeNativeDownloadAuthorization, session: SessionContext) throws { if !valid { throw ProbeNativeDownloadFailure.revoked } }
    func acquire(_ authorization: ProbeNativeDownloadAuthorization, attempt: UUID) -> ProbeNativeDownloadLease {
        acquisitions += 1; return ProbeNativeDownloadLease(connection: physical, session: session)
    }
    func release(_ authorization: ProbeNativeDownloadAuthorization, generation: UUID) {}
}
func probeDownloadFixture() -> (ListSnapshot, RecordingEntry) {
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC"), firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let row = RecordingEntry(index: "1", originalName: "sample", recordedTime: "20260101000000", byteCount: 73)
    return (ListSnapshot(session: session, independentCount: 1, entries: [row], coveredRanges: [1...1], completeness: .complete), row)
}
@Suite struct ProbeNativeDownloadSourceTests {
    @Test func grantRequiresExplicitTargetsAndOutputConfirmation() throws {
        let (snapshot,row) = probeDownloadFixture()
        #expect(throws: ProbeNativeDownloadFailure.authorizationRequired) { try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: URL(fileURLWithPath: "/synthetic"), confirmedTargets: false, confirmedOutput: true) }
        #expect(throws: ProbeNativeDownloadFailure.outputNotConfirmed) { try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: URL(fileURLWithPath: "/synthetic"), confirmedTargets: true, confirmedOutput: false) }
    }
    @Test func freshSNAndAttemptBindingPrecedeDownloadAndNoBeginOccursOnConstruction() async throws {
        let (snapshot,row) = probeDownloadFixture()
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: URL(fileURLWithPath: "/synthetic"), confirmedTargets: true, confirmedOutput: true)
        let connector = ProbeDownloadConnector(snapshot.session)
        let source = ProbeNativeDownloadSource(authorization: grant, connector: connector)
        #expect(await connector.acquisitions == 0)
        let token = UUID(), request = DownloadRequest(session: snapshot.session, entry: row, candidate: .none)
        let transfer = try await source.begin(request, attempt: token)
        #expect(transfer.outcome == .sent)
        #expect(await connector.physical.commands.count == 1)
        #expect(await connector.physical.commands.first?.attempt == token)
        await source.end(attempt: token)
        await #expect(throws: ProbeNativeDownloadFailure.staleAttempt) { try await source.begin(request, attempt: token) }
    }
}

@Suite struct ProbeNativeDownloadBindingTests {
    @Test func differentAuthenticatedSNIsRejectedBeforeAnyDownloadWrite() async throws {
        let (snapshot,row) = probeDownloadFixture()
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: URL(fileURLWithPath: "/synthetic"), confirmedTargets: true, confirmedOutput: true)
        let wrong = SessionContext(generation: UUID(), identity: .verifiedSerial("WRONG-SYNTHETIC"), firmware: snapshot.session.firmware)
        let connector = ProbeDownloadConnector(wrong)
        let source = ProbeNativeDownloadSource(authorization: grant, connector: connector)
        await #expect(throws: ProbeNativeDownloadFailure.identityChanged) {
            try await source.begin(DownloadRequest(session: snapshot.session, entry: row, candidate: .none), attempt: UUID())
        }
        #expect(await connector.physical.commands.isEmpty)
        #expect(await connector.physical.closes == 1)
    }
    @Test(arguments: [false, true])
    func wrongPhysicalEpochOrAttemptCannotBeRelabelledIntoDownload(changeAttempt: Bool) async throws {
        let (snapshot,row) = probeDownloadFixture()
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: URL(fileURLWithPath: "/synthetic"), confirmedTargets: true, confirmedOutput: true)
        let connector = ProbeDownloadConnector(snapshot.session)
        let source = ProbeNativeDownloadSource(authorization: grant, connector: connector)
        let token = UUID(), request = DownloadRequest(session: snapshot.session, entry: row, candidate: .none)
        let result = try await source.begin(request, attempt: token)
        let physical = connector.physical
        await physical.send(.packet(generation: changeAttempt ? physical.generation : UUID(), attempt: changeAttempt ? UUID() : token, bytes: Data()))
        await #expect(throws: BluetoothFailure.staleGeneration) {
            for try await _ in result.input {}
        }
        await source.end(attempt: token)
    }
    @Test func unselectedTargetNeverAcquiresOrWritesAndReadOnlyCapabilityStaysClosed() async throws {
        let (snapshot,row) = probeDownloadFixture()
        let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: [row], outputDirectory: URL(fileURLWithPath: "/synthetic"), confirmedTargets: true, confirmedOutput: true)
        let connector = ProbeDownloadConnector(snapshot.session), other = RecordingEntry(index: "1", originalName: "not-selected", recordedTime: row.recordedTime, byteCount: 73)
        let source = ProbeNativeDownloadSource(authorization: grant, connector: connector)
        await #expect(throws: ProbeNativeDownloadFailure.invalidTarget) {
            try await source.begin(DownloadRequest(session: snapshot.session, entry: other, candidate: .none), attempt: UUID())
        }
        #expect(await connector.acquisitions == 0)
    }
}
