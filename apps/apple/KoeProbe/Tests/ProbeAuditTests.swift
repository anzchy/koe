import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
@testable import KoeProbeCore

@Suite struct ProbeAuditTests {
    @Test func partialOverlappingAndDuplicateNameCatalogsCannotProveCompleteness() throws {
        let entries = (1...8).map(probeBatchEntry), base = probeBatchList((1...8).map(probeBatchEntry))
        let wrongRanges = ListSnapshot(session: base.session, independentCount: 8, entries: entries, coveredRanges: [1...5,4...8], completeness: .complete)
        #expect(throws: ProbeBatchIssue.incompleteSnapshot) { try ProbeAuditRules.catalog(wrongRanges) }
        let partial = probeBatchList(entries, complete: false)
        #expect(throws: ProbeBatchIssue.incompleteSnapshot) { try ProbeAuditRules.catalog(partial) }
        let ambiguous = probeBatchList([probeBatchEntry(1), probeBatchEntry(1)])
        #expect(throws: ProbeBatchIssue.ambiguousOriginal) { try ProbeAuditRules.catalog(ambiguous) }
        #expect(try ProbeAuditRules.catalog(probeBatchList([])).isEmpty)
    }
    @Test func onlyVerified025IdentityAndStrictMetadataCanAuthorize() throws {
        let weak = SessionContext(generation: UUID(), identity: .weakAdvertisement(manufacturerPrefix: Data([1]), name: "Get-Synthetic"),
            firmware: FirmwareEvidence(advertisementVersion: "0.1.8", deviceInformationVersion: "0.1.8"))
        #expect(throws: ProbeBatchIssue.identityChanged) { try ProbeAuditRules.catalog(probeBatchList([probeBatchEntry(1)], session: weak)) }
        for entry in [RecordingEntry(index: "1", originalName: "../bad", recordedTime: "20260101000000", byteCount: 73),
                      RecordingEntry(index: "1", originalName: "synthetic", recordedTime: "20260230000000", byteCount: 73)] {
            #expect(throws: ProbeBatchIssue.invalidSelection) { try ProbeAuditRules.catalog(probeBatchList([entry])) }
        }
    }
    @Test func missingBaselineOrDuplicateAuthorizationNeverEmitsDownload() async throws {
        let baseline = probeBatchList([probeBatchEntry(1)]), source = ProbeBatchSource()
        let auditor = ProbeBatchAuditor(reads: [], reconnections: [])
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: ProbeBatchClock())
        await #expect(throws: ProbeBatchIssue.invalidSelection) { try await batch.start(requests: [], baseline: baseline) }
        let request = probeBatchRequests(baseline)[0]
        await #expect(throws: ProbeBatchIssue.invalidSelection) { try await batch.start(requests: [request,request], baseline: baseline) }
        #expect(await source.sentCount() == 0)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
