import Foundation
import Testing
import KoeDownload
import KoeTestSupport

private actor DownloadR2StateLog {
    private var states: [DownloadItemState] = []
    private var progress = 0
    func append(_ event: DownloadQueueEvent) {
        switch event {
        case .state(_, let state): states.append(state)
        case .progress: progress += 1
        default: break
        }
    }
    func saw(_ state: DownloadItemState) -> Bool { states.contains(state) }
    func progressCount() -> Int { progress }
}

@Suite struct DownloadR2StateTests {
    @Test func completionValidationAndSavedStatesArriveWithoutAdvancingThrottleClock() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource(), clock = DownloadManualClock(), log = DownloadR2StateLog()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock)
        let updates = await queue.updates()
        let listener = Task { for await event in updates { await log.append(event) } }
        _ = try await queue.enqueue(downloadRequest())
        try await queue.start()
        try await downloadEventually { await log.progressCount() == 1 }
        let token = await source.attempts()[0]
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await source.send(try downloadSizeFrame() + downloadDataFrame(raw, end: 73), on: token)
        try await downloadEventually { await log.saw(.awaitingCompletion) }
        #expect(await clock.elapsed() == .zero)
        #expect(await log.progressCount() == 1)
        await source.send(try downloadDoneFrame(), on: token); await source.finish(on: token)
        try await downloadEventually { await log.saw(.saved) }
        #expect(await log.saw(.validating))
        #expect(await clock.elapsed() == .zero)
        #expect(await log.progressCount() == 1)
        await queue.shutdown(); await listener.value
    }

    @Test(arguments: [false, true])
    func failedAndCancelledStatesAreImmediateWithoutAnExtraProgressRefresh(cancel: Bool) async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource(), clock = DownloadManualClock(), log = DownloadR2StateLog()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock)
        let updates = await queue.updates()
        let listener = Task { for await event in updates { await log.append(event) } }
        _ = try await queue.enqueue(downloadRequest())
        try await queue.start()
        try await downloadEventually { await log.progressCount() == 1 }
        let token = await source.attempts()[0]
        await source.send(try downloadSizeFrame() + downloadDataFrame(Data([79]), end: 1), on: token)
        try await downloadEventually { await queue.snapshot().receivedBytes == 1 }
        if cancel { await queue.cancel() } else { await source.fail(on: token) }
        let expected: DownloadItemState = cancel ? .cancelled : .failed
        try await downloadEventually { await log.saw(expected) }
        #expect(await clock.elapsed() == .zero)
        #expect(await log.progressCount() == 1)
        await queue.shutdown(); await listener.value
    }
}
