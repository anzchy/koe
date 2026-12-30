import Foundation
import Testing
import KoeDownload
import KoeTestSupport

private enum C4QueueBoundary: Equatable, Sendable {
    case journalEntered, journalAcknowledged, adapterVerify, adapterBegin
}

private struct C4QueueTraceSnapshot: Sendable {
    let events: [C4QueueBoundary]
    let checkpoints: [DownloadLifecycleCheckpoint]
    let verifications: Int
    let attempts: [UUID]
}

private actor C4QueueTrace {
    private var events: [C4QueueBoundary] = []
    private var checkpoints: [DownloadLifecycleCheckpoint] = []
    private var verifications = 0
    private var attempts: [UUID] = []
    private var first: C4QueueBoundary?
    private var waiters: [CheckedContinuation<C4QueueBoundary, Never>] = []

    private func boundary(_ value: C4QueueBoundary) {
        events.append(value)
        if first == nil {
            first = value
            let waiting = waiters; waiters.removeAll()
            for waiter in waiting { waiter.resume(returning: value) }
        }
    }
    func entered(_ checkpoint: DownloadLifecycleCheckpoint) {
        checkpoints.append(checkpoint); boundary(.journalEntered)
    }
    func acknowledged() { boundary(.journalAcknowledged) }
    func verified() { verifications += 1; boundary(.adapterVerify) }
    func began(_ attempt: UUID) { attempts.append(attempt); boundary(.adapterBegin) }
    func firstBoundary() async -> C4QueueBoundary {
        if let first { return first }
        return await withCheckedContinuation { waiters.append($0) }
    }
    func snapshot() -> C4QueueTraceSnapshot {
        .init(events: events, checkpoints: checkpoints, verifications: verifications, attempts: attempts)
    }
}

private actor C4QueueGate {
    private var opened: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(open: Bool) { opened = open }
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        opened = true
        let waiting = waiters; waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

// This recorder is only an acknowledgement gate for the real Queue. It is not
// a Store transaction, a persistent history adapter or a process-reopen proof.
private actor C4QueueRecorder: DownloadLifecycleJournal {
    let trace: C4QueueTrace
    let gate: C4QueueGate
    let fails: Bool
    init(trace: C4QueueTrace, gate: C4QueueGate, fails: Bool = false) {
        self.trace = trace; self.gate = gate; self.fails = fails
    }
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws {
        await trace.entered(checkpoint)
        await gate.wait()
        if fails { throw DownloadIssue.storageFailure }
        await trace.acknowledged()
    }
}

private actor C4QueueAdapter: DownloadSource {
    let trace: C4QueueTrace
    let verificationGate: C4QueueGate
    let bytes: Data
    let wire = DownloadScriptedSource()
    init(trace: C4QueueTrace, gate: C4QueueGate, bytes: Data) {
        self.trace = trace; verificationGate = gate; self.bytes = bytes
    }
    func verify(_ request: DownloadRequest) async -> DownloadVerification {
        await trace.verified()
        await verificationGate.wait()
        return await wire.verify(request)
    }
    func begin(_ request: DownloadRequest, attempt: UUID) async -> DownloadTransferStart {
        await trace.began(attempt)
        let transfer = await wire.begin(request, attempt: attempt)
        await wire.send(bytes, on: attempt)
        await wire.finish(on: attempt)
        return transfer
    }
    func end(attempt: UUID) async { await wire.end(attempt: attempt) }
}

private enum C4QueueProbeError: Error { case missingFinishedEvent }
private func c4QueueFinished(_ stream: AsyncThrowingStream<DownloadEvent, Error>) async throws -> DownloadReport {
    for try await event in stream {
        if case .finished(let report) = event { return report }
    }
    throw C4QueueProbeError.missingFinishedEvent
}

@Suite(.serialized) struct DownloadLifecycleQueueBarrierTests {
    @Test func journalAcknowledgementPrecedesActualAdapterRequests() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = C4QueueTrace(), journalGate = C4QueueGate(open: false), verifyGate = C4QueueGate(open: false)
        let recorder = C4QueueRecorder(trace: trace, gate: journalGate)
        let source = C4QueueAdapter(trace: trace, gate: verifyGate, bytes: try downloadNormalWire())
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root),
                                  clock: DownloadManualClock(), lifecycleJournal: recorder)
        let item = try await queue.enqueue(downloadRequest())
        let events = await queue.events(for: item)
        let start = Task { try await queue.start() }
        // Either real boundary completes this rendezvous. An unwired journal
        // reaches adapterVerify and FAILS; it does not hang on a missing callback.
        let first = await trace.firstBoundary()
        let before = await trace.snapshot()
        #expect(first == .journalEntered)
        #expect(before.verifications == 0 && before.attempts.isEmpty)
        await journalGate.release()
        await verifyGate.release()
        try await start.value
        let report = try await c4QueueFinished(events)
        let after = await trace.snapshot()
        var ordered = false
        if let ack = after.events.firstIndex(of: .journalAcknowledged),
           let verify = after.events.firstIndex(of: .adapterVerify) { ordered = ack < verify }
        #expect(ordered)
        #expect(after.checkpoints.first?.itemID == item)
        #expect(after.checkpoints.first?.attemptID == after.attempts.first)
        #expect(after.checkpoints.first?.effectiveBytes == 0)
        if case .saved(let copy) = report.download {
            #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
        } else { Issue.record("Acknowledged request did not preserve the normal save control") }
        await queue.shutdown()
    }

    @Test func cancellationWhileJournalIsHeldNeverStartsAnAdapterRequest() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = C4QueueTrace(), journalGate = C4QueueGate(open: false), verifyGate = C4QueueGate(open: false)
        let recorder = C4QueueRecorder(trace: trace, gate: journalGate)
        let source = C4QueueAdapter(trace: trace, gate: verifyGate, bytes: try downloadNormalWire())
        let cancellation = AsyncStream<Void>.makeStream()
        defer { cancellation.continuation.finish() }
        let probe = DownloadPublicationProbe(synchronous: { phase, _ in
            if phase == .cancellationObserved { cancellation.continuation.yield(()) }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root),
            clock: DownloadManualClock(), publicationProbe: probe, lifecycleJournal: recorder)
        let item = try await queue.enqueue(downloadRequest())
        let events = await queue.events(for: item)
        let start = Task { try await queue.start() }
        let first = await trace.firstBoundary()
        #expect(first == .journalEntered)
        let cancel = Task { await queue.cancelRemaining() }
        var iterator = cancellation.stream.makeAsyncIterator()
        let observedCancellation = await iterator.next()
        #expect(observedCancellation != nil)
        // The existing synchronous probe witnesses the actual cancel actor turn;
        // a late journal return cannot race ahead of that turn's cancellation flag.
        await journalGate.release()
        await verifyGate.release()
        try await start.value
        await cancel.value
        let report = try await c4QueueFinished(events)
        let observed = await trace.snapshot()
        #expect(observed.checkpoints.first?.itemID == item)
        #expect(observed.verifications == 0 && observed.attempts.isEmpty)
        #expect(report.download == .cancelled)
        await queue.shutdown()
    }

    @Test func journalFailureStopsRequestsAndCannotBecomeSavedOrContinueTheBatch() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = C4QueueTrace(), journalGate = C4QueueGate(open: true), verifyGate = C4QueueGate(open: true)
        let recorder = C4QueueRecorder(trace: trace, gate: journalGate, fails: true)
        let source = C4QueueAdapter(trace: trace, gate: verifyGate, bytes: try downloadNormalWire())
        let settled = AsyncStream<Bool>.makeStream(), settledGate = C4QueueGate(open: false)
        defer { settled.continuation.finish() }
        let probe = DownloadPublicationProbe(asynchronous: { phase, context in
            if phase == .queueSettled {
                settled.continuation.yield(context.automaticContinuationPlanned ?? true)
                await settledGate.wait()
            }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root),
            clock: DownloadManualClock(), publicationProbe: probe, lifecycleJournal: recorder)
        let item = try await queue.enqueue(downloadRequest(name: "first"))
        _ = try await queue.enqueue(downloadRequest(name: "second"))
        let events = await queue.events(for: item)
        let start = Task { try await queue.start() }
        let report = try await c4QueueFinished(events)
        var iterator = settled.stream.makeAsyncIterator()
        let plannedContinuation = await iterator.next()
        let observed = await trace.snapshot()
        #expect(observed.checkpoints.first?.itemID == item)
        #expect(observed.verifications == 0 && observed.attempts.isEmpty)
        #expect(report.download == .failed(.storageFailure))
        #expect(plannedContinuation == false)
        let files = FileManager.default.fileExists(atPath: root.path)
            ? try FileManager.default.contentsOfDirectory(atPath: root.path) : []
        #expect(files.isEmpty)
        // Freeze at the real post-close observer before automatic advancement,
        // then explicitly clean up the waiting item. No sleep/polling oracle.
        await queue.cancelRemaining()
        await settledGate.release()
        try await start.value
        await queue.shutdown()
    }

    @Test func nilJournalPreservesTheExistingStrictSavedBytesPath() async throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trace = C4QueueTrace()
        let source = C4QueueAdapter(trace: trace, gate: C4QueueGate(open: true), bytes: try downloadNormalWire())
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root),
                                  clock: DownloadManualClock())
        let item = try await queue.enqueue(downloadRequest())
        let events = await queue.events(for: item)
        try await queue.start()
        let report = try await c4QueueFinished(events)
        let observed = await trace.snapshot()
        #expect(observed.checkpoints.isEmpty && observed.verifications == 1 && observed.attempts.count == 1)
        #expect(report.registration == nil)
        if case .saved(let copy) = report.download {
            #expect(copy.byteCount == 73)
            #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
        } else { Issue.record("Nil journal changed the existing strict save path") }
        await queue.shutdown()
    }
}
