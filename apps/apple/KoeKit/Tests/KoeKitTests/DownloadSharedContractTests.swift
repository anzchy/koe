import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport

private struct DownloadVerifiedSource: DownloadSource {
    let verifier: DownloadSelectionVerifier
    let source: DownloadScriptedSource
    func verify(_ request: DownloadRequest) async -> DownloadVerification { await verifier.check(request) }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart { await source.begin(request, attempt: attempt) }
    func end(attempt: UUID) async { await source.end(attempt: attempt) }
}

@Suite struct DownloadSharedContractTests {
    @Test func sharedStubsRevalidateTheWholeSelectedSnapshotWithoutTickets12Or13() async throws {
        let request = downloadRequest()
        let baseline = ListSnapshot(session: request.session, independentCount: 1, entries: [request.entry], coveredRanges: [1...1], completeness: .complete)
        let sessions = SessionStub(context: request.session), lists = ListStub(snapshot: baseline)
        let verifier = DownloadSelectionVerifier(sessions: sessions, lists: lists, baseline: baseline)
        #expect(await verifier.check(request) == .unchanged)
        let changed = RecordingEntry(index: "1", originalName: "different", recordedTime: "20260101000000", byteCount: 73)
        await lists.replace(with: ListSnapshot(session: request.session, independentCount: 1, entries: [changed], coveredRanges: [1...1], completeness: .complete))
        #expect(await verifier.check(request) == .changed)
        let source = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: DownloadVerifiedSource(verifier: verifier, source: source), directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(request)
        try await queue.start()
        #expect(await source.attempts().isEmpty)
        #expect(await queue.failureHistory(for: id) == [.reselectRequired])
        await queue.shutdown()
    }
}
