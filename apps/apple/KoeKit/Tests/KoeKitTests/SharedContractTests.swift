import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport

private func session(_ serial: String = "synthetic-card") -> SessionContext {
    SessionContext(generation: UUID(), identity: .verifiedSerial(serial),
                   firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
}
private let entry = RecordingEntry(index: "1", originalName: "synthetic", recordedTime: "20260101000000", byteCount: 73)

@Suite struct SharedContractTests {
    @Test func ticket02CanInjectSessionChangesAndLateCallbacksWithoutListOrDownload() async throws {
        let first = session()
        let stub: any SessionProviding = SessionStub(context: first)
        #expect(try await stub.currentSession() == first)
        try await stub.verify(first)
        let mutable = try #require(stub as? SessionStub)
        await mutable.replace(with: session())
        await #expect(throws: SessionFailure.staleSession) { try await stub.verify(first) }
        await mutable.replace(with: session("other-synthetic-card"))
        await #expect(throws: SessionFailure.identityChanged) { try await stub.verify(first) }
    }

    @Test func ticket03CanInjectDriftAndCandidatesWithoutConnectionOrDisk() async throws {
        let context = session()
        let snapshot = ListSnapshot(session: context, independentCount: 1, entries: [entry],
                                    coveredRanges: [1...1], completeness: .complete)
        let candidate = CandidateCopy(sourceIdentity: context.identity, location: URL(fileURLWithPath: "/synthetic/missing"), entry: entry,
                                      state: .missing, contentDigest: nil)
        let mutable = ListStub(snapshot: snapshot, candidate: .candidate(candidate))
        let stub: any ListProviding = mutable
        #expect(try await stub.revalidate(snapshot) == snapshot)
        #expect(try await stub.candidate(for: entry) == .candidate(candidate))
        await mutable.replace(with: ListSnapshot(session: context, independentCount: 2, entries: [entry],
                                                coveredRanges: [1...1], completeness: .partial))
        await #expect(throws: SessionFailure.incompleteSnapshot) { try await stub.revalidate(snapshot) }
    }

    @Test func ticket04CanConsumeEventsAndStorageFaultsWithoutOtherTickets() async throws {
        let copy = LocalCopy(location: URL(fileURLWithPath: "/synthetic/new"), byteCount: 73, contentDigest: "synthetic-digest")
        let report = DownloadReport(download: .saved(copy), retention: RetentionResult(status: .unknown))
        let expected: [DownloadEvent] = [.effectiveBytes(received: 73, target: 73), .validating, .finished(report)]
        let stub: any DownloadProviding = DownloadStub(script: expected)
        let request = DownloadRequest(session: session(), entry: entry, candidate: .none)
        var observed: [DownloadEvent] = []
        for try await event in await stub.events(for: request) { observed.append(event) }
        #expect(observed == expected)
        #expect(report.download == .saved(copy))
        #expect(report.retention.status == .unknown)
        let storage: any CopyStorage = StorageStub(inspection: .damaged, shouldFail: true)
        await #expect(throws: DownloadFailure.storageFailure) { try await storage.preserve(copy, disposition: .keepNew) }
        let clock: any DownloadTimeSource = ManualDownloadClock()
        #expect(await clock.elapsed() == .zero)
    }
}
