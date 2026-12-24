import Foundation
import Testing
import KoeDownload
import KoeTestSupport

@Suite struct DownloadQueueRecoveryTests {
    @Test func thirdOfTenFailsPausesThenSkipContinuesWithoutLateDataContamination() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        var queued: [UUID] = []
        for index in 0..<10 { queued.append(try await queue.enqueue(downloadRequest(name: "synthetic-\(index)"))) }
        let ids = queued
        try await queue.start()
        for index in 0..<2 {
            try await downloadEventually { await source.attempts().count == index + 1 }
            let token = await source.attempts()[index]
            await source.send(try downloadNormalWire(), on: token); await source.finish(on: token)
        }
        try await downloadEventually { await source.attempts().count == 3 }
        let failedToken = await source.attempts()[2]
        await source.fail(on: failedToken)
        try await downloadEventually { await queue.report(for: ids[2]) != nil }
        #expect(await source.attempts().count == 3)
        #expect(await queue.snapshot().state == .paused)
        try await queue.skip(ids[2])
        #expect(await source.attempts().count == 4)
        let fourth = await source.attempts()[3]
        await source.injectLate(try downloadNormalWire(), oldAttempt: failedToken, into: fourth)
        await source.send(try downloadSizeFrame() + downloadDataFrame(Data([79]), end: 1), on: fourth)
        try await downloadEventually { await queue.snapshot().items.first { $0.id == ids[3] }?.received == 1 }
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await source.send(try downloadDataFrame(raw, end: 73) + downloadDoneFrame(), on: fourth)
        await source.finish(on: fourth)
        for index in 4..<10 {
            try await downloadEventually { await source.attempts().count == index + 1 }
            let token = await source.attempts()[index]
            await source.send(try downloadNormalWire(), on: token); await source.finish(on: token)
        }
        try await downloadEventually { await queue.snapshot().state == .partial }
        let snapshot = await queue.snapshot()
        #expect(snapshot.completedCount == 9 && snapshot.skippedCount == 1 && snapshot.failureHistory == 1)
        #expect(snapshot.targetBytes == 9 * 73 && snapshot.receivedBytes == 9 * 73)
        #expect(await queue.failureHistory(for: ids[2]) == [.invalidTransfer])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 9)
        await queue.shutdown()
    }

    @Test func manualRetryRevalidatesResetsOnlyFailedBytesAndCanFinishNormally() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest())
        let failed = try await queue.enqueue(downloadRequest(name: "other"))
        try await queue.start()
        let a = await source.attempts()[0]
        await source.send(try downloadNormalWire(), on: a); await source.finish(on: a)
        try await downloadEventually { await source.attempts().count == 2 }
        let b = await source.attempts()[1]
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await source.send(try downloadSizeFrame() + downloadDataFrame(raw.prefix(40), end: 40), on: b)
        try await downloadEventually { await queue.snapshot().items.first { $0.id == failed }?.received == 40 }
        await source.fail(on: b)
        try await downloadEventually { await queue.report(for: failed) != nil }
        #expect(await queue.snapshot().receivedBytes == 113)
        await source.setVerification(.unknown)
        await #expect(throws: DownloadIssue.stateUnknown) { try await queue.retry(failed) }
        #expect(await source.attempts().count == 2)
        await source.setVerification(.unchanged)
        try await queue.retry(failed)
        #expect(await queue.snapshot().receivedBytes == 73)
        #expect(await queue.snapshot().items.first { $0.id == first }?.state == .saved)
        let c = await source.attempts()[2]
        await source.send(try downloadNormalWire(), on: c); await source.finish(on: c)
        try await downloadEventually { await queue.snapshot().state == .completed }
        #expect(await queue.snapshot().failureHistory == 1)
        #expect(await queue.snapshot().unresolvedFailures == 0)
        await queue.shutdown()
    }

    @Test func changedSelectionNeverResumesOldQueueAndUnknownStillAllowsCancellation() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(downloadRequest())
        _ = try await queue.enqueue(downloadRequest())
        try await queue.start()
        await source.fail(on: source.attempts()[0])
        try await downloadEventually { await queue.report(for: id) != nil }
        await source.setVerification(.changed)
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.skip(id) }
        await source.setVerification(.unchanged)
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(id) }
        #expect(await source.attempts().count == 1)
        await source.setVerification(.unknown)
        await queue.cancelRemaining()
        #expect(await queue.snapshot().fraction == nil)
        #expect(await queue.snapshot().state == .cancelled)
        await queue.shutdown()
    }

    @Test func cancelAndSwitchRequireExplicitChoiceAndNeverLeavePartialFormalCopy() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest())
        let second = try await queue.enqueue(downloadRequest(name: "other"))
        try await queue.start()
        let token = await source.attempts()[0]
        await source.send(try downloadSizeFrame() + downloadDataFrame(Data([79]), end: 1), on: token)
        try await downloadEventually { await queue.snapshot().receivedBytes == 1 }
        #expect(try await queue.switchImmediately(to: second, confirmed: false) == false)
        #expect(await source.attempts().count == 1)
        #expect(try await queue.switchImmediately(to: second, confirmed: true))
        #expect(await queue.snapshot().items.first { $0.id == first }?.state == .cancelled)
        #expect(await queue.snapshot().receivedBytes == 0)
        #expect(await source.endedAttempts().contains(token))
        await queue.cancelRemaining()
        #expect(await queue.snapshot().fraction == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        await queue.shutdown()
    }

    @Test func unknownSendDoesNotAutomaticallyRetry() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadScriptedSource()
        await source.setOutcome(.unknown)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(downloadRequest())
        try await queue.start()
        #expect(await source.attempts().count == 1)
        #expect(await queue.failureHistory(for: id) == [.sendUnconfirmed])
        await #expect(throws: DownloadIssue.busy) { try await queue.start() }
        #expect(await source.attempts().count == 1)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        await queue.shutdown()
    }
}
