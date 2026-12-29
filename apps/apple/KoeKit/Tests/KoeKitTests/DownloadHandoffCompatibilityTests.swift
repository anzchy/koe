import Foundation
import Testing
import KoeDownload
import KoeTestSupport

// No KoeStore import/dependency is needed for the nil-persistence P1 control.
// These tests are not substitutes for the still-missing managed handoff seam.
@Suite struct DownloadHandoffCompatibilityTests {
    @Test func defaultQueueStillSavesStrictCompleteBytesWithoutPersistence() async throws {
        let source = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(downloadRequest())
        let stream = await queue.events(for: id)
        try await queue.start()
        let token = try #require(await source.attempts().first)
        await source.send(try downloadNormalWire(), on: token)
        await source.finish(on: token)
        let report = try await downloadBounded {
            for try await event in stream { if case .finished(let value) = event { return value } }
            throw DownloadIssue.stateUnknown
        }
        guard case .saved(let copy) = report.download else {
            Issue.record("default download did not save"); await queue.shutdown(); return
        }
        #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
        #expect(await source.attempts() == [token])
        #expect(await queue.snapshot().items.first?.state == .saved)
        await queue.cancelRemaining(); await queue.shutdown()
        #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
    }

    @Test func defaultCancellationBeforePublicationCleansOwnPartAndSendsNothingElse() async throws {
        let source = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let first = try await queue.enqueue(downloadRequest())
        _ = try await queue.enqueue(downloadRequest(name: "synthetic-later-item"))
        let stream = await queue.events(for: first)
        try await queue.start()
        let token = try #require(await source.attempts().first)
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        await source.send(try downloadSizeFrame() + downloadDataFrame(Data(raw.prefix(1)), end: 1), on: token)
        let observed = try await downloadBounded {
            for try await event in stream { if case .effectiveBytes(let received, _) = event { return received } }
            throw DownloadIssue.stateUnknown
        }
        #expect(observed == 1)
        await queue.cancelRemaining(); await queue.shutdown()
        #expect(await source.attempts() == [token])
        #expect(await queue.snapshot().items.allSatisfy { $0.state == .cancelled })
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
