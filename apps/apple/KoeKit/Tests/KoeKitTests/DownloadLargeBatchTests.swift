import Foundation
import Testing
import KoeProtocol
import KoeDownload
import KoeTestSupport

@Suite struct DownloadLargeBatchTests {
    @Test func realOneMiBSaveAndWaitingNineMiBAreOneOfTwoAndTenPercent() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource(), clock = DownloadManualClock()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock)
        let first = try await queue.enqueue(downloadRequest(size: 1_048_576))
        _ = try await queue.enqueue(downloadRequest(size: 9_437_184, name: "other"))
        try await queue.start()
        let token = await source.attempts()[0]
        let raw = try DownloadSyntheticOgg.exactSize(1_048_576)
        await source.send(try downloadSizeFrame(1_048_576), on: token)
        for offset in stride(from: 0, to: raw.count, by: 8188) {
            let end = min(offset + 8188, raw.count)
            await source.send(try downloadDataFrame(raw.subdata(in: offset..<end), end: UInt32(end)), on: token)
        }
        await source.send(try downloadDoneFrame(1_048_576), on: token)
        await source.finish(on: token)
        try await downloadEventually(timeout: .seconds(30)) { await queue.report(for: first) != nil }
        let snapshot = await queue.snapshot()
        #expect(snapshot.completedCount == 1 && snapshot.items.count == 2)
        #expect(snapshot.receivedBytes == 1_048_576 && snapshot.targetBytes == 10_485_760)
        #expect(snapshot.fraction == 0.1)
        let report = try #require(await queue.report(for: first))
        guard case .saved(let copy) = report.download else { Issue.record("missing large copy"); await queue.shutdown(); return }
        #expect(try Data(contentsOf: copy.location) == raw)
        await queue.cancelRemaining()
        #expect(await queue.snapshot().state == .cancelled)
        #expect(try Data(contentsOf: copy.location) == raw)
        await queue.shutdown()
    }
}
