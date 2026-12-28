import Foundation
import Testing
import KoeDownload
import KoeTestSupport

// Delivers a completed verification fact even if its requester was cancelled.
// A changed device/catalog remains a fact; cancellation must not erase it.
private actor DownloadR2FactSource: DownloadSource {
    let wire: DownloadScriptedSource
    var holdNext = false
    var pending: CheckedContinuation<DownloadVerification, Never>?
    init(_ wire: DownloadScriptedSource) { self.wire = wire }
    func hold() { holdNext = true }
    func waiting() -> Bool { pending != nil }
    func release(_ result: DownloadVerification) { pending?.resume(returning: result); pending = nil }
    func verify(_ request: DownloadRequest) async -> DownloadVerification {
        if holdNext { holdNext = false; return await withCheckedContinuation { pending = $0 } }
        return await wire.verify(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async -> DownloadTransferStart { await wire.begin(request, attempt: attempt) }
    func end(attempt: UUID) async { await wire.end(attempt: attempt) }
}

@Suite struct DownloadR2InvalidationTests {
    @Test func changedResultSurvivesCancellationOfAnotherItemAndStaleControlGeneration() async throws {
        let wire = DownloadScriptedSource(), source: DownloadR2FactSource
        source = DownloadR2FactSource(wire)
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "first")), b = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start(); await wire.fail(on: wire.attempts()[0])
        try await downloadEventually { await queue.report(for: a) != nil }
        await source.hold()
        let retry = Task { try await queue.retry(a) }
        try await downloadEventually { await source.waiting() }
        await queue.cancelItem(b)
        await source.release(.changed)
        do { try await retry.value; Issue.record("changed retry unexpectedly succeeded") }
        catch let issue as DownloadIssue { #expect([.stateUnknown, .reselectRequired].contains(issue)) }
        await wire.setVerification(.unchanged)
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(a) }
        #expect(await wire.attempts().count == 1)
        await queue.shutdown()
    }

    @Test func changedResultSurvivesRequestingTaskCancellation() async throws {
        let wire = DownloadScriptedSource(), source: DownloadR2FactSource
        source = DownloadR2FactSource(wire)
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest())
        try await queue.start(); await wire.fail(on: wire.attempts()[0])
        try await downloadEventually { await queue.report(for: a) != nil }
        await source.hold()
        let retry = Task { try await queue.retry(a) }
        try await downloadEventually { await source.waiting() }
        retry.cancel(); await source.release(.changed)
        await #expect(throws: DownloadIssue.cancelled) { try await retry.value }
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(a) }
        #expect(await wire.attempts().count == 1)
        await queue.shutdown()
    }

    @Test func naturalCompletionCannotEraseChangedFactOrRestartOldWaitingChoice() async throws {
        let wire = DownloadScriptedSource(), source: DownloadR2FactSource
        source = DownloadR2FactSource(wire)
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "first")), b = try await queue.enqueue(downloadRequest(name: "second"))
        let waitingStream = await queue.events(for: b)
        try await queue.start()
        let token = await wire.attempts()[0]
        await source.hold()
        let switching = Task { try await queue.switchImmediately(to: b, confirmed: true) }
        try await downloadEventually { await source.waiting() }
        await wire.send(try downloadNormalWire(), on: token); await wire.finish(on: token)
        try await downloadEventually { await queue.report(for: a) != nil }
        await source.release(.changed)
        do { _ = try await switching.value; Issue.record("stale switch unexpectedly succeeded") }
        catch let issue as DownloadIssue { #expect([.stateUnknown, .reselectRequired].contains(issue)) }
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.start() }
        await #expect(throws: DownloadIssue.reselectRequired) { try await queue.retry(b) }
        #expect(await wire.attempts().count == 1)
        #expect(try await downloadCollect(waitingStream).map(\.download) == [.failed(.interrupted)])
        await queue.shutdown()
    }
}
