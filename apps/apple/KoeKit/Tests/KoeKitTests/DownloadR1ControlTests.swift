import Foundation
import Testing
import KoeDownload
import KoeTestSupport

private actor DownloadR1GateSource: DownloadSource {
    let wire: DownloadScriptedSource
    private var holdNext = false
    private var pending: CheckedContinuation<DownloadVerification, any Error>?
    init(_ wire: DownloadScriptedSource) { self.wire = wire }
    func holdVerification() { holdNext = true }
    func isWaiting() -> Bool { pending != nil }
    func release(_ value: DownloadVerification = .unchanged) { pending?.resume(returning: value); pending = nil }
    private func cancelGate() { pending?.resume(throwing: CancellationError()); pending = nil }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification {
        if holdNext {
            holdNext = false
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DownloadVerification, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { pending = continuation }
                }
            } onCancel: { Task { await self.cancelGate() } }
        }
        return await wire.verify(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async -> DownloadTransferStart { await wire.begin(request, attempt: attempt) }
    func end(attempt: UUID) async { await wire.end(attempt: attempt) }
}

@Suite struct DownloadR1ControlTests {
    @Test func secondRetryCannotStealAnOperationWhileFirstVerifierIsSuspended() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadR1GateSource(wire)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(downloadRequest())
        try await queue.start(); await wire.fail(on: wire.attempts()[0])
        try await downloadEventually { await queue.report(for: id) != nil }
        await source.holdVerification()
        let first = Task { try await queue.retry(id) }
        try await downloadEventually { await source.isWaiting() }
        await #expect(throws: DownloadIssue.busy) { try await queue.retry(id) }
        #expect(await wire.attempts().count == 1)
        await source.release()
        do { try await first.value } catch { Issue.record("first retry lost ownership") }
        #expect(await wire.attempts().count == 2)
        await queue.shutdown()
    }

    @Test(arguments: [true, false])
    func retryAndSkipAreMutuallyExclusiveBeforeSuspending(firstRetries: Bool) async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadR1GateSource(wire)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(downloadRequest(name: "first"))
        _ = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start(); await wire.fail(on: wire.attempts()[0])
        try await downloadEventually { await queue.report(for: id) != nil }
        // CI60-TAP-BEGIN
        timerDiagnosticControlTap(firstRetries, .firstReportSeen)
        // CI60-TAP-END
        await source.holdVerification()
        let operation = Task { if firstRetries { try await queue.retry(id) } else { try await queue.skip(id) } }
        try await downloadEventually { await source.isWaiting() }
        // CI60-TAP-BEGIN
        timerDiagnosticControlTap(firstRetries, .verifierHeld)
        // CI60-TAP-END
        if firstRetries { await #expect(throws: DownloadIssue.busy) { try await queue.skip(id) } }
        else { await #expect(throws: DownloadIssue.busy) { try await queue.retry(id) } }
        #expect(await wire.attempts().count == 1)
        await source.release()
        do { try await operation.value } catch { /*CI60-TAP-BEGIN*/timerDiagnosticControlTap(firstRetries, .operationThrew, error); /*CI60-TAP-END*/Issue.record("first recovery operation lost ownership") }
        // CI60-TAP-BEGIN
        timerDiagnosticControlTap(firstRetries, .operationFinished)
        // CI60-TAP-END
        #expect(await wire.begunRequests().map(\.entry.originalName) == (firstRetries ? ["first", "first"] : ["first", "second"]))
        await queue.shutdown()
    }

    @Test func switchCannotReorderQueueWhileRetryOwnsVerification() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadR1GateSource(wire)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let failed = try await queue.enqueue(downloadRequest(name: "first"))
        let b = try await queue.enqueue(downloadRequest(name: "second")), c = try await queue.enqueue(downloadRequest(name: "third"))
        try await queue.start(); await wire.fail(on: wire.attempts()[0])
        try await downloadEventually { await queue.report(for: failed) != nil }
        await source.holdVerification()
        let retry = Task { try await queue.retry(failed) }
        try await downloadEventually { await source.isWaiting() }
        await #expect(throws: DownloadIssue.busy) { try await queue.switchImmediately(to: c, confirmed: true) }
        #expect(await queue.snapshot().items.filter { $0.state == .waiting }.map(\.id) == [b,c])
        await source.release()
        do { try await retry.value } catch { Issue.record("retry should still own its operation") }
        await queue.shutdown()
    }

    @Test func confirmedSwitchVerifiesBeforeCancellingCurrentTask() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadR1GateSource(wire)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "first")), b = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start()
        await source.holdVerification()
        let operation = Task { try await queue.switchImmediately(to: b, confirmed: true) }
        try await downloadEventually { await source.isWaiting() }
        #expect(await wire.endedAttempts().isEmpty)
        #expect(await queue.snapshot().items.first { $0.id == a }?.state == .receiving)
        #expect(await queue.snapshot().items.first { $0.id == b }?.state == .waiting)
        await source.release()
        #expect(try await operation.value)
        #expect(await wire.begunRequests().map(\.entry.originalName) == ["first", "second"])
        await queue.shutdown()
    }

    @Test func unknownContextOrUnqueuedTargetCannotInterruptCurrentTask() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DownloadQueue(source: wire, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "first")), b = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start()
        await #expect(throws: DownloadIssue.stateUnknown) { try await queue.switchImmediately(to: UUID(), confirmed: true) }
        await #expect(throws: DownloadIssue.stateUnknown) { try await queue.switchImmediately(to: a, confirmed: true) }
        await wire.setVerification(.unknown)
        await #expect(throws: DownloadIssue.stateUnknown) { try await queue.switchImmediately(to: b, confirmed: true) }
        #expect(await wire.endedAttempts().isEmpty)
        #expect(await queue.snapshot().items.first { $0.id == a }?.state == .receiving)
        #expect(await wire.attempts().count == 1)
        await queue.shutdown()
    }

    @Test func targetCancellationDuringVerificationIsRecheckedBeforeAnyInterruption() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadR1GateSource(wire)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "first")), b = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start()
        await source.holdVerification()
        let switching = Task { try await queue.switchImmediately(to: b, confirmed: true) }
        try await downloadEventually { await source.isWaiting() }
        let cancelling = Task { await queue.cancelItem(b) }
        try await downloadEventually { await queue.snapshot().items.first { $0.id == b }?.state == .cancelled }
        await source.release()
        await cancelling.value
        await #expect(throws: DownloadIssue.stateUnknown) { try await switching.value }
        #expect(await queue.snapshot().items.first { $0.id == a }?.state == .receiving)
        #expect(await wire.endedAttempts().isEmpty)
        await queue.shutdown()
    }
    @Test func queueGenerationChangeInvalidatesSuspendedRetryEvenWhenTargetStateIsUnchanged() async throws {
        let wire = DownloadScriptedSource(), root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DownloadR1GateSource(wire)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let a = try await queue.enqueue(downloadRequest(name: "first")), b = try await queue.enqueue(downloadRequest(name: "second"))
        try await queue.start(); await wire.fail(on: wire.attempts()[0])
        try await downloadEventually { await queue.report(for: a) != nil }
        await source.holdVerification()
        let retry = Task { try await queue.retry(a) }
        try await downloadEventually { await source.isWaiting() }
        await queue.cancelItem(b)
        #expect(await queue.snapshot().items.first { $0.id == a }?.state == .failed)
        await source.release()
        await #expect(throws: DownloadIssue.stateUnknown) { try await retry.value }
        #expect(await wire.attempts().count == 1)
        try await queue.retry(a)
        #expect(await wire.attempts().count == 2)
        await queue.shutdown()
    }

}
