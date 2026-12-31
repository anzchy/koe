import Foundation
import Testing
import KoeDownload
@testable import KoeTestSupport

struct DownloadTestTimeout: Error {}
func downloadEventually(timeout: Duration = .seconds(5), attribution: (@Sendable (UInt64?, UInt64?) -> Void)? = nil, _ condition: @escaping @Sendable () async -> Bool) async throws {
    let armLo = attribution == nil ? nil : CIAttributionProbe.rawTick()
    let deadline = ContinuousClock.now.advanced(by: timeout)
    let armHi = attribution == nil ? nil : CIAttributionProbe.rawTick()
    attribution?(armLo, armHi)
    while !(await condition()) {
        if ContinuousClock.now >= deadline { throw DownloadTestTimeout() }
        try await ContinuousClock().sleep(for: .milliseconds(1))
    }
}
func downloadBounded<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask { try await ContinuousClock().sleep(for: .seconds(5)); throw DownloadTestTimeout() }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
func downloadNormalWire() throws -> Data { try SyntheticHex.decode(downloadContract().downloads.first { $0.id == "normal" }!.notifications[0]) }

@Suite struct DownloadQueueTests {
    @Test func startsOnlyOneSelectedTaskAndDoesNotAutoStartSecond() async throws {
        let source = DownloadScriptedSource()
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest())
        _ = try await queue.enqueue(downloadRequest())
        try await queue.start()
        #expect(await source.attempts().count == 1)
        #expect(await queue.snapshot().items.first { $0.id == first }?.state == .receiving)
        await queue.shutdown()
    }

    @Test func fullSequenceFinishesAndSeparatesSavedResultFromRetention() async throws {
        let source = DownloadScriptedSource()
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let stream = await queue.events(for: downloadRequest())
        let producer = Task {
            try await downloadEventually { await source.attempts().count == 1 }
            let token = await source.attempts()[0]
            await source.send(try downloadNormalWire(), on: token)
            await source.finish(on: token)
        }
        let events = try await downloadBounded {
            var values: [DownloadEvent] = []
            for try await event in stream { values.append(event) }
            return values
        }
        try await producer.value
        #expect(events.contains(.validating))
        let report = try #require(events.compactMap { if case .finished(let report) = $0 { return report }; return nil }.first)
        guard case .saved(let copy) = report.download else { Issue.record("no saved copy"); await queue.shutdown(); return }
        #expect(report.retention.status == .unknown)
        #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
        #expect(await queue.allRetentionConfirmed() == false)
        await queue.shutdown()
    }

    @Test func nextFileWaitsForSafeEndAcknowledgement() async throws {
        let source = DownloadScriptedSource()
        await source.holdEnd()
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest())
        let second = try await queue.enqueue(downloadRequest(name: "other"))
        try await queue.start()
        let token = await source.attempts()[0]
        await source.send(try downloadNormalWire(), on: token)
        await source.finish(on: token)
        await source.waitForEnd()
        #expect(await source.attempts().count == 1)
        #expect(await queue.snapshot().items.first { $0.id == second }?.state == .waiting)
        await source.releaseEnd()
        try await downloadEventually { await source.attempts().count == 2 }
        #expect(await queue.snapshot().items.first { $0.id == first }?.state == .saved)
        #expect(await source.endedAttempts() == [token])
        let next = await source.attempts()[1]
        await source.send(try downloadNormalWire(), on: next)
        await source.finish(on: next)
        try await downloadEventually { await queue.snapshot().state == .completed }
        #expect(await queue.snapshot().completedCount == 2)
        await queue.shutdown()
    }
}
