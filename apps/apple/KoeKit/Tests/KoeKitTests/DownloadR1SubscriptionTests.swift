import Foundation
import Testing
import KoeDownload
import KoeTestSupport

func downloadCollect(_ stream: AsyncThrowingStream<DownloadEvent, Error>) async throws -> [DownloadReport] {
    try await downloadBounded {
        var reports: [DownloadReport] = []
        for try await event in stream { if case .finished(let report) = event { reports.append(report) } }
        return reports
    }
}

@Suite struct DownloadR1SubscriptionTests {
    @Test func cancelAllFinishesActiveAndWaitingSubscriptionsWithSeparateReports() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = await queue.events(for: downloadRequest(name: "first"))
        try await downloadEventually { await source.attempts().count == 1 }
        let b = await queue.events(for: downloadRequest(name: "waiting"))
        let ids = await queue.snapshot().items.map(\.id)
        await queue.cancel()
        #expect(await queue.report(for: ids[0])?.download == .cancelled)
        #expect(await queue.report(for: ids[1])?.download == .cancelled)
        #expect(try await downloadCollect(a).map(\.download) == [.cancelled])
        #expect(try await downloadCollect(b).map(\.download) == [.cancelled])
        #expect(await source.attempts().count == 1)
        await queue.shutdown()
    }

    @Test func cancellingOnlyWaitingItemFinishesItsStreamWithoutTouchingActiveItem() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = await queue.events(for: downloadRequest(name: "first"))
        try await downloadEventually { await source.attempts().count == 1 }
        let b = await queue.events(for: downloadRequest(name: "waiting"))
        let ids = await queue.snapshot().items.map(\.id)
        await queue.cancelItem(ids[1])
        #expect(await queue.report(for: ids[1])?.download == .cancelled)
        #expect(await queue.snapshot().items[0].state == .receiving)
        #expect(try await downloadCollect(b).map(\.download) == [.cancelled])
        let token = await source.attempts()[0]
        await source.send(try downloadNormalWire(), on: token); await source.finish(on: token)
        let reports = try await downloadCollect(a)
        guard case .saved = reports.first?.download else { Issue.record("active result lost"); await queue.shutdown(); return }
        #expect(await source.attempts().count == 1)
        await queue.shutdown()
    }
}

@Suite struct DownloadR1MultipleSubscriptionTests {
    @Test func everyObserverOfAWaitingItemGetsCancellationAndCachedTerminalReplay() async throws {
        let source = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        _ = await queue.events(for: downloadRequest(name: "active"))
        try await downloadEventually { await source.attempts().count == 1 }
        let original = await queue.events(for: downloadRequest(name: "waiting"))
        let id = try #require(await queue.snapshot().items.last?.id)
        let second = await queue.events(for: id), third = await queue.events(for: id)
        await queue.cancelItem(id)
        for stream in [original, second, third] { #expect(try await downloadCollect(stream).map(\.download) == [.cancelled]) }
        #expect(try await downloadCollect(queue.events(for: id)).map(\.download) == [.cancelled])
        #expect(await queue.report(for: id)?.download == .cancelled)
        await queue.shutdown()
    }

    @Test func skipKeepsFailureHistoryAndFinishesAllItemObserversWhileNextItemCompletes() async throws {
        let source = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = await queue.events(for: downloadRequest(name: "first"))
        try await downloadEventually { await source.attempts().count == 1 }
        let b = await queue.events(for: downloadRequest(name: "waiting"))
        let ids = await queue.snapshot().items.map(\.id)
        let a2 = await queue.events(for: ids[0]), b2 = await queue.events(for: ids[1])
        await source.fail(on: source.attempts()[0])
        for stream in [a, a2] { #expect(try await downloadCollect(stream).map(\.download) == [.failed(.invalidContent)]) }
        try await queue.skip(ids[0])
        #expect(try await downloadCollect(queue.events(for: ids[0])).map(\.download) == [.failed(.invalidContent)])
        let token = await source.attempts()[1]
        await source.send(try downloadNormalWire(), on: token); await source.finish(on: token)
        for stream in [b, b2] {
            let result = try await downloadCollect(stream)
            #expect(result.count == 1)
            guard case .saved = result.first?.download else { Issue.record("next item did not finish"); continue }
        }
        #expect(await queue.snapshot().state == .partial)
        #expect(await queue.snapshot().failureHistory == 1)
        #expect(await queue.snapshot().skippedCount == 1)
        await queue.shutdown()
    }
}
