#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeSession
import KoeProtocol
@testable import KoeStore

private struct R3Watchdog: Error {}
private func r3Bounded<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask(operation: body)
        group.addTask { try await ContinuousClock().sleep(for: .seconds(5)); throw R3Watchdog() }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw R3Watchdog() }
        return result
    }
}
private actor R3Gate {
    private var open = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { waiter.resume(throwing: CancellationError()) }
                else if open { waiter.resume() }
                else { waiters[id] = waiter }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    func release() { open = true; let all = waiters.values; waiters.removeAll(); for waiter in all { waiter.resume() } }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}
// Only a private fixture rendezvous: no policy copy, polling or yield countdown.
private final class R3Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DownloadPublicationProbePhase: [DownloadPublicationProbeContext]] = [:]
    private var waiters: [UUID: (DownloadPublicationProbePhase, Int, CheckedContinuation<DownloadPublicationProbeContext, any Error>)] = [:]
    func emit(_ phase: DownloadPublicationProbePhase, _ context: DownloadPublicationProbeContext) {
        lock.lock(); values[phase, default: []].append(context)
        var ready: [(CheckedContinuation<DownloadPublicationProbeContext, any Error>, DownloadPublicationProbeContext)] = []
        for id in Array(waiters.keys) {
            if let (expected, count, waiter) = waiters[id], expected == phase, let all = values[phase], all.count >= count {
                ready.append((waiter, all[count - 1])); waiters.removeValue(forKey: id)
            }
        }
        lock.unlock(); for (waiter, value) in ready { waiter.resume(returning: value) }
    }
    func next(_ phase: DownloadPublicationProbePhase, occurrence: Int = 1) async throws -> DownloadPublicationProbeContext {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                lock.lock()
                if Task.isCancelled { lock.unlock(); waiter.resume(throwing: CancellationError()); return }
                if let all = values[phase], all.count >= occurrence { let value = all[occurrence - 1]; lock.unlock(); waiter.resume(returning: value); return }
                waiters[id] = (phase, occurrence, waiter); lock.unlock()
            }
        } onCancel: {
            self.lock.lock(); let waiter = self.waiters.removeValue(forKey: id)?.2; self.lock.unlock()
            waiter?.resume(throwing: CancellationError())
        }
    }
}
private actor R3Sessions: SessionProviding {
    private var value: SessionContext
    init(_ value: SessionContext) { self.value = value }
    func currentSession() -> SessionContext { value }
    func verify(_ expected: SessionContext) throws { guard value == expected else { throw SessionFailure.staleSession } }
    func replace(_ next: SessionContext) { value = next }
}
private struct R3ListingWire: ListingAdapter {
    let entries: [RecordingEntry]
    func independentCount(_ request: ListingRequest) -> ListingCountReply { .init(request: request, count: entries.count) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        let text: String = request.range.map { i -> String in
            let entry = entries[i - 1]; return "\(i),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }.joined()
        return .init(request: request, notifications: [try Frame(command: 0x0043, body: Data(text.utf8)).encoded()])
    }
}
private actor R3Source: DownloadSource {
    private var channels: [UUID: AsyncThrowingStream<DownloadInput, any Error>.Continuation] = [:]
    private var tokens: [UUID] = []
    private var waiters: [UUID: (Int, CheckedContinuation<Void, any Error>)] = [:]
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) -> DownloadTransferStart {
        let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        channels[attempt] = pair.continuation; tokens.append(attempt)
        for id in Array(waiters.keys) {
            if let (count, waiter) = waiters[id], tokens.count >= count { waiters.removeValue(forKey: id); waiter.resume() }
        }
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) { channels.removeValue(forKey: attempt)?.finish() }
    func attempts() -> [UUID] { tokens }
    func send(_ wire: Data, attempt: UUID) { channels[attempt]?.yield(.bytes(attempt: attempt, wire)) }
    func finish(_ attempt: UUID) { channels[attempt]?.yield(.windowEnded(attempt: attempt)) }
    func waitForStarts(_ count: Int) async throws {
        if tokens.count >= count { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { waiter.resume(throwing: CancellationError()) }
                else { waiters[id] = (count, waiter) }
            }
        } onCancel: { Task { await self.cancelWait(id) } }
    }
    private func cancelWait(_ id: UUID) { waiters.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
}
private func r3Wire(_ bytes: Data) throws -> Data {
    func u32(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }) }
    let count = UInt32(bytes.count)
    return try Frame(command: 0x0245, body: u32(count)).encoded()
        + Frame(command: 0x0345, body: u32(count) + bytes).encoded()
        + Frame(command: 0x0445, body: u32(count)).encoded()
}
private func r3Selection(_ bytes: Data) async throws -> (R3Sessions, RecordingListing, [ListingSelection]) {
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-C1-C2-SEAM"),
        firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-seam-\($0)", recordedTime: "20260101000000", byteCount: UInt64(bytes.count)) }
    let sessions = R3Sessions(session), listing = RecordingListing(sessions: sessions, adapter: R3ListingWire(entries: entries))
    let read = try await listing.refresh()
    guard read.isDownloadReady else { throw StoreIssue.invalidRequest }
    let first = try await listing.prepareSelection(entries[0]), second = try await listing.prepareSelection(entries[1])
    return (sessions, listing, [first, second])
}
private func r3Request(_ selection: ListingSelection) -> DownloadRequest {
    .init(session: selection.session, entry: selection.entry, candidate: selection.candidate, forceDownload: selection.forceDownload)
}

@Suite struct DownloadRegistrationSeamTests {
    @Test func aDurableReceiptCannotLoseItsActualCompletePartWhenCancellationReentersPreparedAwait() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (sessions, lists, choices) = try await r3Selection(fixture.bytes)
        let adapter = DownloadRegistrationAdapter(library: library, selection: choices[0], sessions: sessions, lists: lists)
        let source = R3Source(), gate = R3Gate(), journal = R3Journal()
        let probe = DownloadPublicationProbe(synchronous: { phase, context in journal.emit(phase, context) }, asynchronous: { phase, context in
            await adapter.observe(phase, context)
            if phase == .prepared {
                journal.emit(.prepared, context) // occurrence2: real receipt callback completed
                try? await gate.wait()
            }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe)
        do {
            _ = try await queue.enqueue(r3Request(choices[0])); try await queue.start()
            let attempt = try #require(await source.attempts().first)
            await source.send(try r3Wire(fixture.bytes), attempt: attempt); await source.finish(attempt)
            let context = try await r3Bounded { try await journal.next(.prepared, occurrence: 2) }
            let observation = try #require(await adapter.observation(for: attempt))
            let receipt = try #require(observation.receipt) // actual SQLite callback completed, not a fabricated DTO
            #expect(receipt.intent.attemptID.rawValue == attempt)
            let cancellation = Task { await queue.cancelRemaining() }
            _ = try await r3Bounded { try await journal.next(.cancellationObserved) }
            _ = await queue.snapshot() // barrier after cancellation's first actor turn
            let material = try #require(context.prepared)
            let part = try? Data(contentsOf: material.partialLocation), saved = try? Data(contentsOf: material.destination)
            #expect(part == fixture.bytes || saved == fixture.bytes) // expected genuine RED: current cancel/discard deletes it
            await gate.release(); await cancellation.value
            #expect(await source.attempts() == [attempt])
            await queue.shutdown(); await library.close()
        } catch { await gate.release(); await queue.shutdown(); await library.close(); throw error }
    }

    @Test func registrationPendingAfterRealPublicationCannotAdvanceTheWaitingQueueItem() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (sessions, lists, choices) = try await r3Selection(fixture.bytes)
        let batch = BatchID()
        let first = DownloadRegistrationAdapter(library: library, selection: choices[0], sessions: sessions, lists: lists, batchID: batch)
        let second = DownloadRegistrationAdapter(library: library, selection: choices[1], sessions: sessions, lists: lists, batchID: batch)
        let source = R3Source(), journal = R3Journal()
        let probe = DownloadPublicationProbe(asynchronous: { phase, context in
            let adapter = context.request.entry.originalName == choices[0].entry.originalName ? first : second
            await adapter.observe(phase, context); journal.emit(phase, context)
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe)
        do {
            _ = try await queue.enqueue(r3Request(choices[0])); _ = try await queue.enqueue(r3Request(choices[1]))
            try await queue.start(); let attempt = try #require(await source.attempts().first)
            try await library.withValidatedDatabase { database in
                try database.validatedWrite { try $0.execute(sql: "CREATE TRIGGER r3_abort BEFORE INSERT ON registration_operations BEGIN SELECT RAISE(ABORT,'synthetic registration failure'); END") }
            }
            await source.send(try r3Wire(fixture.bytes), attempt: attempt); await source.finish(attempt)
            let settled = try await r3Bounded { try await journal.next(.queueSettled) }
            let observation = try #require(await first.observation(for: attempt))
            #expect(observation.resolution?.state == .savedPendingRegistration)
            #expect(settled.automaticContinuationPlanned == false) // expected RED: no registration acknowledgment gates P1 advance
            if settled.automaticContinuationPlanned == true { try await r3Bounded { try await source.waitForStarts(2) } }
            #expect(await source.attempts() == [attempt])
            guard let report = settled.report, case .saved(let copy) = report.download else { throw StoreIssue.invalidCompleteFile }
            #expect(try Data(contentsOf: copy.location) == fixture.bytes)
            await queue.shutdown(); await library.close()
        } catch { await queue.shutdown(); await library.close(); throw error }
    }

    @Test func lastPublicationCheckCannotFollowAReplacedManagedAudioRootEvenForTheSamePartInode() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (sessions, lists, choices) = try await r3Selection(fixture.bytes)
        let adapter = DownloadRegistrationAdapter(library: library, selection: choices[0], sessions: sessions, lists: lists)
        let source = R3Source(), journal = R3Journal(), gate = R3Gate()
        let probe = DownloadPublicationProbe(asynchronous: { phase, context in
            await adapter.observe(phase, context); journal.emit(phase, context)
            if phase == .prepared { try? await gate.wait() }
        })
        let audio = LibraryLayout(root: fixture.root).audioDirectory
        let moved = fixture.root.location.appendingPathComponent("audio-moved-synthetic")
        let outside = fixture.sandbox.appendingPathComponent("outside-synthetic-audio")
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: audio), publicationProbe: probe)
        var swapped = false
        func restoreRoot() throws {
            if swapped {
                // Remove only this test's own symlink, never either complete inode.
                guard try FileManager.default.destinationOfSymbolicLink(atPath: audio.path) == outside.path else { throw StoreIssue.linkedObject }
                try FileManager.default.removeItem(at: audio)
                try FileManager.default.moveItem(at: moved, to: audio); swapped = false
            }
        }
        do {
            _ = try await queue.enqueue(r3Request(choices[0])); try await queue.start()
            let attempt = try #require(await source.attempts().first)
            await source.send(try r3Wire(fixture.bytes), attempt: attempt); await source.finish(attempt)
            let context = try await r3Bounded { try await journal.next(.prepared) }
            let observed = try #require(await adapter.observation(for: attempt)), receipt = try #require(observed.receipt)
            let material = try #require(context.prepared)
            try FileManager.default.moveItem(at: audio, to: moved)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            // An adversarial but wholly test-owned alias preserves byte/hash/
            // inode evidence while changing the managed parent identity.
            try FileManager.default.linkItem(at: moved.appendingPathComponent(material.partialLocation.lastPathComponent),
                to: outside.appendingPathComponent(material.partialLocation.lastPathComponent))
            try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: outside); swapped = true
            await gate.release()
            _ = try await r3Bounded { try await journal.next(.queueSettled) }
            #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent(material.destination.lastPathComponent).path)) // expected RED: current publisher follows the replaced parent
            #expect((try? Data(contentsOf: outside.appendingPathComponent(material.partialLocation.lastPathComponent))) == fixture.bytes) // no redirected cleanup outside the managed root
            #expect(try Data(contentsOf: moved.appendingPathComponent(material.partialLocation.lastPathComponent)) == fixture.bytes)
            try restoreRoot()
            #expect(try await library.registration(for: receipt.intent.operationID) == nil)
            await queue.shutdown(); await library.close()
        } catch {
            await gate.release(); await queue.shutdown(); try? restoreRoot(); await library.close(); throw error
        }
    }

    @Test func aMintedSelectionMustBeFreshlyReverifiedRatherThanTrustingSourceUnchangedFlag() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (sessions, lists, choices) = try await r3Selection(fixture.bytes)
        let adapter = DownloadRegistrationAdapter(library: library, selection: choices[0], sessions: sessions, lists: lists)
        let source = R3Source(), journal = R3Journal()
        let probe = DownloadPublicationProbe(synchronous: { phase, context in journal.emit(phase, context) },
            asynchronous: { phase, context in await adapter.observe(phase, context) })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe)
        let old = choices[0].session
        await sessions.replace(.init(generation: UUID(), identity: old.identity, firmware: old.firmware))
        _ = try await queue.enqueue(r3Request(choices[0])); do { try await queue.start() } catch {}
        let context = try await r3Bounded { try await journal.next(.beforeRequest) }
        let observation = try #require(await adapter.observation(for: context.attemptID))
        #expect(observation.intent == nil && observation.issue == .invalidRequest)
        // This positive concerns genuine selection verification. Refusing the
        // send itself needs the not-yet-implemented policy acknowledgment seam.
        await queue.shutdown(); await library.close()
    }

    @Test func managedRequestMustNotStartAfterItsExistingLibraryRootDisappears() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let (sessions, lists, choices) = try await r3Selection(fixture.bytes)
        let adapter = DownloadRegistrationAdapter(library: library, selection: choices[0], sessions: sessions, lists: lists)
        let source = R3Source(), journal = R3Journal()
        let probe = DownloadPublicationProbe(synchronous: { phase, context in journal.emit(phase, context) },
            asynchronous: { phase, context in await adapter.observe(phase, context) })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory), publicationProbe: probe)
        let moved = fixture.sandbox.appendingPathComponent("moved-synthetic-managed-root")
        try FileManager.default.moveItem(at: fixture.root.location, to: moved)
        _ = try await queue.enqueue(r3Request(choices[0])); do { try await queue.start() } catch {}
        let context = try await r3Bounded { try await journal.next(.beforeRequest) }
        let observation = try #require(await adapter.observation(for: context.attemptID))
        #expect(observation.intent == nil)
        #expect(observation.issue == .rootMissing || observation.issue == .rootIdentityMismatch)
        #expect(await source.attempts().isEmpty) // expected RED: observer cannot refuse source.begin
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
        await queue.shutdown(); await library.close()
    }
}
#endif
