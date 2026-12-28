import Foundation
import Testing
import KoeSession
import KoeDownload
import KoeTestSupport

@Suite struct DownloadQueueOrderingTests {
    @Test func reorderingWaitingDoesNotInterruptCurrentFile() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest(name: "first"))
        let second = try await queue.enqueue(downloadRequest(name: "second"))
        let third = try await queue.enqueue(downloadRequest(name: "third"))
        try await queue.start()
        let token = await source.attempts()[0]
        await source.send(try downloadSizeFrame() + downloadDataFrame(Data([79]), end: 1), on: token)
        try await downloadEventually { await queue.snapshot().receivedBytes == 1 }
        try await queue.reorderWaiting([third, second])
        #expect(await source.attempts().count == 1)
        #expect(await queue.snapshot().items.first { $0.id == first }?.received == 1)
        await source.send(try downloadDataFrame(SyntheticHex.decode(downloadContract().expected_hex), end: 73) + downloadDoneFrame(), on: token)
        await source.finish(on: token)
        try await downloadEventually { await source.attempts().count == 2 }
        #expect(await source.begunRequests().map(\.entry.originalName) == ["first", "third"])
        #expect(await queue.snapshot().items.first { $0.id == second }?.state == .waiting)
        await queue.shutdown()
    }

    @Test func cancellingCurrentPausesWaitingUntilAnExplicitResume() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest())
        _ = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start()
        await queue.cancelItem(first)
        #expect(await queue.snapshot().state == .paused)
        #expect(await source.attempts().count == 1)
        try await queue.start()
        #expect(await source.attempts().count == 2)
        await queue.shutdown()
    }

    @Test func retentionUpdatesNeverEraseSavedResultOrTriggerDownloadAndKeepObservations() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = downloadRequest(), source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(request)
        try await queue.start()
        let token = await source.attempts()[0]
        await source.send(try downloadNormalWire(), on: token); await source.finish(on: token)
        try await downloadEventually { await queue.report(for: id) != nil }
        let saved = try #require(await queue.report(for: id))
        let before = ListSnapshot(session: request.session, independentCount: 1, entries: [request.entry], coveredRanges: [1...1], completeness: .complete)
        let after = ListSnapshot(session: request.session, independentCount: 0, entries: [], coveredRanges: [], completeness: .complete)
        try await queue.updateRetention(for: id, result: RetentionResult(status: .anomalous, observations: [before, after]))
        let anomalous = try #require(await queue.report(for: id))
        #expect(anomalous.download == saved.download)
        #expect(anomalous.retention.status == .anomalous && anomalous.retention.observations == [before, after])
        #expect(await queue.allRetentionConfirmed() == false)
        try await queue.updateRetention(for: id, result: RetentionResult(status: .unknown))
        #expect(await queue.report(for: id)?.retention.observations == [before, after])
        #expect(await source.attempts().count == 1)
        guard case .saved(let copy) = anomalous.download else { Issue.record("lost copy"); await queue.shutdown(); return }
        #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
        await queue.shutdown()
    }
}
