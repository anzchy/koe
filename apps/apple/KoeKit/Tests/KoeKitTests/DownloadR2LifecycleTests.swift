import Foundation
import Testing
import KoeDownload
import KoeTestSupport

@Suite struct DownloadR2LifecycleTests {
    @Test func invalidatedQueueRejectsBothEnqueueAndAutomaticStreamWithoutHanging() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: wire, directory: try DownloadDirectory(root: root))
        _ = try await queue.enqueue(downloadRequest())
        await wire.setVerification(.changed)
        try await queue.start()
        let count = await queue.snapshot().items.count
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.enqueue(downloadRequest(name: "new")) }
        let stream = await queue.events(for: downloadRequest(name: "new-stream"))
        await #expect(throws: DownloadIssue.reselectRequired) { try await downloadCollect(stream) }
        #expect(await queue.snapshot().items.count == count)
        #expect(await wire.attempts().isEmpty)
        await queue.shutdown()
    }

    @Test func streamSubmittedDuringCancellationCloseFailsBoundedlyAndNeedsExplicitResume() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: wire, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "active"))
        try await queue.start()
        await wire.holdEnd()
        let cancellation = Task { await queue.cancelItem(a) }
        await wire.waitForEnd()
        let stream = await queue.events(for: downloadRequest(name: "during-close"))
        await wire.releaseEnd(); await cancellation.value
        await #expect(throws: DownloadIssue.busy) { try await downloadCollect(stream) }
        #expect(await queue.snapshot().items.count == 1)
        let paused = await queue.events(for: downloadRequest(name: "while-paused"))
        await #expect(throws: DownloadIssue.busy) { try await downloadCollect(paused) }
        try await queue.start()
        let resumed = await queue.events(for: downloadRequest(name: "resumed"))
        try await downloadEventually { await wire.attempts().count == 2 }
        let token = await wire.attempts()[1]
        await wire.send(try downloadNormalWire(), on: token); await wire.finish(on: token)
        let results = try await downloadCollect(resumed)
        guard case .saved = results.first?.download else { Issue.record("explicit resume failed"); await queue.shutdown(); return }
        await queue.shutdown()
    }
}

@Suite struct DownloadR2NormalQueueTests {
    @Test func ordinarySuccessCloseStillAcceptsWaitingStreamAndRunsItAfterSafeEnd() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: wire, directory: try DownloadDirectory(root: root))
        let first = await queue.events(for: downloadRequest(name: "first"))
        try await downloadEventually { await wire.attempts().count == 1 }
        let a = await wire.attempts()[0]
        await wire.holdEnd()
        await wire.send(try downloadNormalWire(), on: a); await wire.finish(on: a)
        await wire.waitForEnd()
        let second = await queue.events(for: downloadRequest(name: "second"))
        #expect(await queue.snapshot().items.count == 2)
        #expect(await wire.attempts().count == 1)
        await wire.releaseEnd()
        try await downloadEventually { await wire.attempts().count == 2 }
        let b = await wire.attempts()[1]
        await wire.send(try downloadNormalWire(), on: b); await wire.finish(on: b)
        for stream in [first, second] {
            let reports = try await downloadCollect(stream)
            guard case .saved = reports.first?.download else { Issue.record("normal queue did not complete"); continue }
        }
        await queue.shutdown()
    }
}
