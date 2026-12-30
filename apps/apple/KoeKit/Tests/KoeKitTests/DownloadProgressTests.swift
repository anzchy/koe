import Foundation
import Testing
import KoeDownload
import KoeTestSupport

private actor DownloadEventLog {
    var samples: [(Duration, DownloadBatchSnapshot)] = []
    var states: [DownloadItemState] = []
    func add(_ event: DownloadQueueEvent) {
        switch event {
        case .progress(let snapshot, let at): samples.append((at, snapshot))
        case .state(_, let state): states.append(state)
        default: break
        }
    }
    func progress() -> [(Duration, DownloadBatchSnapshot)] { samples }
    func stateValues() -> [DownloadItemState] { states }
}

@Suite struct DownloadProgressTests {
    @Test func rawAccountingIsImmediateButUIProgressIsAtMostFiveHz() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource(), clock = DownloadManualClock(), log = DownloadEventLog()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock)
        let updates = await queue.updates()
        let listener = Task { for await event in updates { await log.add(event) } }
        _ = try await queue.enqueue(downloadRequest())
        try await queue.start()
        let token = await source.attempts()[0]
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await source.send(try downloadSizeFrame(), on: token)
        for index in 0..<21 {
            try await clock.advance(to: .milliseconds(index * 10))
            await source.send(try downloadDataFrame(Data([raw[index]]), end: UInt32(index + 1)), on: token)
            try await downloadEventually { await queue.snapshot().receivedBytes == UInt64(index + 1) }
        }
        #expect(await queue.snapshot().receivedBytes == 21)
        try await clock.advance(to: .seconds(1))
        try await downloadEventually { await log.progress().last?.1.receivedBytes == 21 }
        let samples = await log.progress()
        #expect(samples.count >= 2)
        for (first, second) in zip(samples, samples.dropFirst()) { #expect(second.0 - first.0 >= .milliseconds(200)) }
        #expect(await log.stateValues().contains(.connecting))
        #expect(await log.stateValues().contains(.receiving))
        await queue.shutdown(); await listener.value
    }

    @Test func inactivityTimerRunsWithoutReceivingMoreEvents() async throws {
        // CI60-TAP-BEGIN
        let observer = TimerOriginalObserver.ifRequested()
        // CI60-TAP-END
        let source = DownloadScriptedSource(/*CI60-TAP-BEGIN*/recorder: observer?.recorder/*CI60-TAP-END*/), clock = DownloadManualClock(/*CI60-TAP-BEGIN*/recorder: observer?.recorder/*CI60-TAP-END*/)
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock)
        let id = try await queue.enqueue(downloadRequest())
        try await queue.start()
        try await clock.advance(to: .seconds(10))
        // CI60-TAP-BEGIN
        // Same helper and same five seconds; the call below is unchanged.
        let downloadEventually = timerOriginalWatch(observer)
        // CI60-TAP-END
        try await downloadEventually { await queue.report(for: id) != nil }
        #expect(await queue.failureHistory(for: id) == [.stalled])
        #expect(await source.attempts().count == 1)
        await queue.shutdown()
    }

    @Test func byteCompletePhaseUsesFiveSecondsAndTimelySignalDisarmsThatTimer() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource(), clock = DownloadManualClock()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock)
        let id = try await queue.enqueue(downloadRequest())
        try await queue.start()
        let token = await source.attempts()[0]
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await source.send(try downloadSizeFrame() + downloadDataFrame(raw, end: 73), on: token)
        try await downloadEventually { await queue.snapshot().items.first?.state == .awaitingCompletion }
        try await clock.advance(to: .seconds(5))
        try await downloadEventually { await queue.report(for: id) != nil }
        #expect(await queue.failureHistory(for: id) == [.completionTimeout])
        await queue.shutdown()
        let otherSource = DownloadScriptedSource(), otherClock = DownloadManualClock()
        let other = DownloadQueue(source: otherSource, directory: try DownloadDirectory(root: root), clock: otherClock)
        let savedID = try await other.enqueue(downloadRequest())
        try await other.start()
        let a = await otherSource.attempts()[0]
        await otherSource.send(try downloadNormalWire(), on: a)
        try await downloadEventually { await other.snapshot().items.first?.state == .awaitingWindowEnd }
        try await otherClock.advance(to: .seconds(20))
        await otherSource.finish(on: a)
        try await downloadEventually { await other.report(for: savedID) != nil }
        #expect(await other.snapshot().state == .completed)
        await other.shutdown()
    }
}
