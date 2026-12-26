import Foundation
import Observation
import Testing
import KoeProtocol
import KoeTransport
import KoeSession
import KoeDownload
import KoeTestSupport
@testable import KoeProbeCore

enum RecoveryR2Interruption: Sendable { case disconnected, stalled, cancelCurrent }

actor RecoveryR2Gate {
    private var entered = false
    private var released = false
    private var arrived: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?
    let onEntry: @Sendable () async -> Void
    init(onEntry: @escaping @Sendable () async -> Void = {}) { self.onEntry = onEntry }
    func enter() async {
        entered = true; arrived?.resume(); arrived = nil
        await onEntry()
        if !released { await withCheckedContinuation { blocked = $0 } }
    }
    func waitForEntry() async { if !entered { await withCheckedContinuation { arrived = $0 } } }
    func release() { released = true; blocked?.resume(); blocked = nil }
}

actor RecoveryR2Clock: DownloadClock, NativeCaptureTestClock {
    private var value: Duration = .zero
    private var sleepers: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    private var registrations: [(Duration, CheckedContinuation<Void, Never>)] = []
    private var submissions: [ContinuousClock.Instant: Duration] = [:]
    func elapsed() -> Duration { value }
    func markSubmission(_ moment: ContinuousClock.Instant) { submissions[moment] = value }
    func submissionTime(at moment: ContinuousClock.Instant) -> Duration? { submissions[moment] }
    func advance(_ delta: Duration) {
        value += delta
        for id in sleepers.filter({ $0.value.0 <= value }).map(\.key) { sleepers.removeValue(forKey: id)?.1.resume() }
    }
    func waitForSleep(until deadline: Duration) async {
        if !sleepers.values.contains(where: { $0.0 == deadline }) {
            await withCheckedContinuation { registrations.append((deadline, $0)) }
        }
    }
    func sleep(until deadline: Duration) async throws {
        try Task.checkCancellation()
        if deadline <= value { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()); return }
                sleepers[id] = (deadline, c)
                let ready = registrations.filter { $0.0 == deadline }
                registrations.removeAll { $0.0 == deadline }
                for registration in ready { registration.1.resume() }
            }
        } onCancel: { Task { await self.cancelSleep(id) } }
    }
    private func cancelSleep(_ id: UUID) { sleepers.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
}

actor RecoveryR2Transfer {
    nonisolated let request: BluetoothDownloadRequest
    nonisolated let generation: UUID
    private let base: NativeRuntimePhysical
    private let output: AsyncThrowingStream<BluetoothDownloadEvent, Error>.Continuation
    private var declared = false
    private var closing = false
    private var closed = false
    private var closeGate: RecoveryR2Gate?
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    init(request: BluetoothDownloadRequest, base: NativeRuntimePhysical,
         output: AsyncThrowingStream<BluetoothDownloadEvent, Error>.Continuation) {
        self.request = request; self.generation = request.generation; self.base = base; self.output = output
    }
    func holdClose(_ gate: RecoveryR2Gate) { closeGate = gate }
    func isClosed() -> Bool { closed }
    func partial(_ bytes: Data) throws {
        declared = true
        let data = try Frame(command: 0x0245, body: recoveryR2Word(73)).encoded()
            + Frame(command: 0x0345, body: recoveryR2Word(16) + bytes.prefix(16)).encoded()
        output.yield(.packet(generation: generation, attempt: request.attempt, bytes: data))
    }
    func complete(_ bytes: Data) async throws {
        var data = Data()
        if !declared { data += try Frame(command: 0x0245, body: recoveryR2Word(73)).encoded(); declared = true }
        data += try Frame(command: 0x0345, body: recoveryR2Word(73) + bytes).encoded()
        data += try Frame(command: 0x0445, body: recoveryR2Word(73)).encoded()
        output.yield(.packet(generation: generation, attempt: request.attempt, bytes: data))
        await base.finishInput()
    }
    func disconnect() { output.finish(throwing: BluetoothFailure.disconnected) }
    func lateGarbage() throws {
        let bad = try Frame(command: 0x0345, body: recoveryR2Word(1) + Data([0xff])).encoded()
            + Frame(command: 0x0445, body: recoveryR2Word(73)).encoded()
        output.yield(.packet(generation: generation, attempt: request.attempt, bytes: bad))
        output.yield(.windowEnded(generation: generation, attempt: request.attempt))
    }
    func foreignWindowEnd(from old: RecoveryR2Transfer) async {
        output.yield(.windowEnded(generation: old.generation, attempt: old.request.attempt))
    }
    func close() async {
        if closed { return }
        if closing { await withCheckedContinuation { closeWaiters.append($0) }; return }
        closing = true
        if let closeGate { await closeGate.enter() }
        await base.close(); output.finish()
        closed = true
        let waiting = closeWaiters; closeWaiters = []
        for waiter in waiting { waiter.resume() }
    }
}
func recoveryR2Word(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }

actor RecoveryR2Harness {
    private var transfers: [RecoveryR2Transfer] = []
    private var registrations: [(Int, CheckedContinuation<RecoveryR2Transfer, Never>)] = []
    private var windows = 0
    private var failWindow = false
    private var windowGate: RecoveryR2Gate?
    func register(_ transfer: RecoveryR2Transfer) {
        transfers.append(transfer)
        let ready = registrations.filter { $0.0 <= transfers.count }
        registrations.removeAll { $0.0 <= transfers.count }
        for waiter in ready { waiter.1.resume(returning: transfers[waiter.0 - 1]) }
    }
    func transfer(_ ordinal: Int) async -> RecoveryR2Transfer {
        if transfers.count >= ordinal { return transfers[ordinal - 1] }
        return await withCheckedContinuation { registrations.append((ordinal, $0)) }
    }
    func transfer(for generation: UUID) -> RecoveryR2Transfer? { transfers.first { $0.generation == generation } }
    func count() -> Int { transfers.count }
    func windowCount() -> Int { windows }
    func failNextWindow() { failWindow = true }
    func holdNextWindow(_ gate: RecoveryR2Gate) { windowGate = gate }
    func readWindow() async throws {
        windows += 1
        let rejected = failWindow; failWindow = false
        if let gate = windowGate { windowGate = nil; await gate.enter() }
        if rejected { throw BluetoothFailure.incompleteWindow }
    }
}

actor RecoveryR2Physical: BluetoothConnection {
    nonisolated let generation: UUID
    let base: NativeRuntimePhysical
    let harness: RecoveryR2Harness
    init(generation: UUID, base: NativeRuntimePhysical, harness: RecoveryR2Harness) { self.generation = generation; self.base = base; self.harness = harness }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome { try await base.writeAuthentication(bytes) }
    func readAuthentication() async throws -> BluetoothPacket { try await base.readAuthentication() }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try await harness.readWindow()
        return try await base.readOnlyWindow(command: command, body: body)
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        try await download(request, onSubmitted: { _ in })
    }
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart {
        let start = try await base.download(request, onSubmitted: onSubmitted)
        let input = try #require(await base.input)
        await harness.register(RecoveryR2Transfer(request: request, base: base, output: input.1))
        return start
    }
    func notices() async -> AsyncStream<BluetoothNotice> { await base.notices() }
    func close() async {
        if let transfer = await harness.transfer(for: generation) { await transfer.close() }
        await base.close()
    }
}

actor RecoveryR2Radio: BluetoothRadio {
    let harness: RecoveryR2Harness
    let clock: RecoveryR2Clock
    let ledger = NativeRuntimeLedger()
    let recordCount: Int
    nonisolated let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5]))
    init(harness: RecoveryR2Harness, clock: RecoveryR2Clock, count: Int = 3) { self.harness = harness; self.clock = clock; self.recordCount = count }
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection {
        guard id == card.id else { throw BluetoothFailure.unavailable }
        let base = try NativeRuntimePhysical(generation: generation, ledger: ledger, recordCount: recordCount, clock: clock, manual: true)
        return RecoveryR2Physical(generation: generation, base: base, harness: harness)
    }
}

@MainActor final class RecoveryR2DisplayClock {
    private var value: Duration = .zero
    func now() -> Duration { value += .seconds(1); return value }
}
@MainActor func recoveryR2Wait(_ condition: @MainActor () -> Bool) async {
    let changes = AsyncStream<Void>.makeStream()
    var iterator = changes.stream.makeAsyncIterator()
    while true {
        let done = withObservationTracking { condition() } onChange: { changes.continuation.yield(()) }
        if done { break }
        _ = await iterator.next()
    }
    changes.continuation.finish()
}
func recoveryR2Wait(_ batch: ProbeBatchCoordinator, _ condition: @Sendable (ProbeBatchSnapshot) -> Bool) async {
    let updates = await batch.updates()
    if condition(await batch.snapshot()) { return }
    for await _ in updates { if condition(await batch.snapshot()) { return } }
}
func recoveryR2Read(_ runtime: ProbeRuntime) async throws -> ListSnapshot {
    let card = try #require(try await runtime.discover().first)
    try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
    return try await runtime.refresh().snapshot
}
@MainActor func recoveryR2Model(_ runtime: ProbeRuntime, list: ListSnapshot, root: URL) -> ProbeNativeDownloadModel {
    let clock = RecoveryR2DisplayClock()
    let display = ProbeDownloadDisplayClock(now: { clock.now() }, sleepUntil: { _ in throw CancellationError() })
    let model = ProbeNativeDownloadModel(runtime: runtime, displayClock: display)
    model.present(list); model.selected = Set(list.entries.indices); model.outputDirectory = root
    model.targetsConfirmed = true; model.outputConfirmed = true
    return model
}
func recoveryR2Payload() throws -> Data { try SyntheticHex.decode(probeBatchContract().expected_hex) }
func recoveryR2Saved(_ report: ProbeBatchItemReport?) throws -> LocalCopy {
    guard case .saved(let copy) = report?.report.download else { throw ProbeBatchIssue.downloadFailed }
    return copy
}
func recoveryR2FormalFiles(_ root: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "ogg" }
}
func recoveryR2Baseline(_ root: URL, count: Int = 3) async throws -> LocalCopy {
    let runtime = try ProbeRuntime(radio: NativeRuntimeRadio(recordCount: count))
    let list = try await recoveryR2Read(runtime)
    let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: [list.entries[1]], outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
    let result = try await runtime.runNativeBatch(grant) { _ in }
    #expect(result.state == .completed && result.reports.first?.outcome == .downloadSucceeded)
    let copy = try recoveryR2Saved(result.reports.first)
    await runtime.disconnect()
    return copy
}

@Suite @MainActor struct ProbeInterruptionRecoveryTests {
    @Test(arguments: [RecoveryR2Interruption.disconnected, .stalled, .cancelCurrent])
    func independentBaselineThenPartialFailureRequiresManualFromZeroRetryAndPreservesSavedItems(interruption: RecoveryR2Interruption) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-recovery-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let baseline = try await recoveryR2Baseline(root.appendingPathComponent("baseline")), baselineBytes = try Data(contentsOf: baseline.location)
        let output = root.appendingPathComponent("recovery"), clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock), clock: clock)
        let list = try await recoveryR2Read(runtime), model = recoveryR2Model(runtime, list: list, root: output)
        let bytes = try recoveryR2Payload()
        model.start()
        let first = await harness.transfer(1); try await first.complete(bytes)
        let interrupted = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await interrupted.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let saved = try recoveryR2Saved(model.reports.first), savedBytes = try Data(contentsOf: saved.location)
        switch interruption {
        case .disconnected: await interrupted.disconnect()
        case .stalled:
            await clock.waitForSleep(until: .seconds(11)); await clock.advance(.seconds(11))
        case .cancelCurrent:
            let accepted = await model.cancelCurrentDownload()
            #expect(accepted)
            guard accepted else { await model.cancel(); return }
        }
        await model.waitUntilSettled()
        #expect(model.canControl && model.active && !model.busy)
        #expect(model.reports.count == 2 && model.reports[1].outcome == .downloadFailed)
        #expect(await harness.count() == 2)
        #expect(try recoveryR2FormalFiles(output).count == 1)
        #expect(try Data(contentsOf: baseline.location) == baselineBytes && Data(contentsOf: saved.location) == savedBytes)
        model.control(.retry)
        let retry = await harness.transfer(3)
        #expect(retry.generation != interrupted.generation && retry.request.attempt != interrupted.request.attempt)
        await recoveryR2Wait { model.progress?.items[1].received == 0 }
        try await interrupted.lateGarbage()
        try await retry.complete(bytes)
        let last = await harness.transfer(4); try await last.complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .completed && model.progress?.completedCount == 3)
        #expect(await harness.count() == 4)
        let recovered = try recoveryR2Saved(model.reports.first { $0.id == model.progress?.items[1].id })
        #expect(try Data(contentsOf: recovered.location) == baselineBytes)
        #expect(try Data(contentsOf: baseline.location) == baselineBytes && Data(contentsOf: saved.location) == savedBytes)
        #expect(try recoveryR2FormalFiles(output).count == 3)
        // The fixture is a synthetic container; no playback/hardware claim.
        await model.cancel()
    }

    @Test func lateListingFailureOnManualRetryCannotProduceCompletionOrAnotherDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-recovery-list-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        await old.disconnect(); await model.waitUntilSettled()
        let gate = RecoveryR2Gate()
        await harness.failNextWindow(); await harness.holdNextWindow(gate)
        model.control(.retry); await gate.waitForEntry()
        try await old.lateGarbage()
        #expect(model.busy && model.batchState != .completed)
        #expect(await harness.count() == 2)
        await gate.release(); await model.waitUntilSettled()
        #expect(model.canControl && model.batchState != .completed)
        #expect(await harness.count() == 2)
        #expect(try recoveryR2FormalFiles(root).count == 1)
        try await old.lateGarbage()
        model.control(.retry)
        try await harness.transfer(3).complete(bytes)
        try await harness.transfer(4).complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .completed && model.progress?.completedCount == 3)
        await model.cancel()
    }

    @Test func foreignOldWindowEndOnNewEpochFailsClosedAndStillNeedsAnotherManualRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-recovery-epoch-r2-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let old = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await old.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let saved = try recoveryR2Saved(model.reports.first), savedBytes = try Data(contentsOf: saved.location)
        await old.disconnect(); await model.waitUntilSettled()
        model.control(.retry)
        let next = await harness.transfer(3)
        await recoveryR2Wait { model.progress?.items[1].received == 0 }
        await next.foreignWindowEnd(from: old)
        await model.waitUntilSettled()
        #expect(model.canControl && model.batchState != .completed)
        #expect(await harness.count() == 3)
        #expect(try recoveryR2FormalFiles(root).count == 1)
        #expect(try Data(contentsOf: saved.location) == savedBytes)
        model.control(.retry)
        try await harness.transfer(4).complete(bytes)
        try await harness.transfer(5).complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .completed && model.progress?.completedCount == 3)
        #expect(await harness.count() == 5)
        await model.cancel()
    }
}

// A bounded observation is a failure guard, not a delay used to make scheduling
// pass. Cancellation removes the waiter so a RED observation cannot hang a group.
enum RecoveryR1ObservationError: Error { case deadline }
actor RecoveryR1Signal<Value: Sendable> {
    private var value: Value?
    private var waiters: [UUID: CheckedContinuation<Value, any Error>] = [:]
    func publish(_ next: Value) {
        guard value == nil else { return }
        value = next
        let pending = waiters; waiters = [:]
        for waiter in pending.values { waiter.resume(returning: next) }
    }
    func wait() async throws -> Value {
        if let value { return value }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters[id] = continuation }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}
func recoveryR1Within<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await ContinuousClock().sleep(for: .seconds(2))
            throw RecoveryR1ObservationError.deadline
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw RecoveryR1ObservationError.deadline }
        return value
    }
}
@MainActor func recoveryR1Observe(_ condition: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
    while true {
        let signal = RecoveryR1Signal<Bool>()
        let done = withObservationTracking { condition() } onChange: { Task { await signal.publish(true) } }
        if done { return true }
        _ = try await signal.wait()
    }
}

extension ProbeInterruptionRecoveryTests {
    @Test func stoppedUnsavedItemCanBeSkippedWithoutSavedClaimOrRedownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-r1-stop-skip-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = RecoveryR2Clock(), harness = RecoveryR2Harness()
        let runtime = try ProbeRuntime(radio: RecoveryR2Radio(harness: harness, clock: clock), clock: clock)
        let model = recoveryR2Model(runtime, list: try await recoveryR2Read(runtime), root: root)
        let bytes = try recoveryR2Payload()
        model.start(); try await harness.transfer(1).complete(bytes)
        let stopped = await harness.transfer(2)
        await clock.advance(.seconds(1)); try await stopped.partial(bytes)
        await recoveryR2Wait { model.progress?.items[1].received == 16 }
        let saved = try recoveryR2Saved(model.reports.first), savedBytes = try Data(contentsOf: saved.location)
        let stoppedID = try #require(model.progress?.items[1].id)
        let nextID = try #require(model.progress?.items[2].id)
        #expect(await model.cancelCurrentDownload())
        await model.waitUntilSettled()
        #expect(model.canControl && model.progress?.items[1].state == .cancelled)
        #expect(try recoveryR2FormalFiles(root).count == 1)
        model.control(.skip)
        let observation = try? await recoveryR1Within {
            try await recoveryR1Observe { model.currentItemID == nextID || !model.busy }
        }
        #expect(observation == true)
        #expect(!model.status.contains("副本已完整保存"))
        let advanced = model.currentItemID == nextID
        #expect(advanced)
        guard advanced else { await model.cancel(); return }
        let next = await harness.transfer(3)
        #expect(next.request.originalName == "sample-3")
        try await stopped.lateGarbage(); try await next.complete(bytes)
        await model.waitUntilSettled()
        #expect(model.batchState == .partial)
        #expect(model.progress?.completedCount == 2 && model.progress?.skippedCount == 1)
        #expect(model.progress?.items.first { $0.id == stoppedID }?.state == .skipped)
        #expect(await harness.count() == 3)
        #expect(try recoveryR2FormalFiles(root).count == 2)
        #expect(try Data(contentsOf: saved.location) == savedBytes)
        await model.cancel()
    }
}
