import Foundation
import Testing
@_spi(CardAccess) import KoeSession
import KoeTransport
@testable import KoeProbeCore

private actor ProbeClock: SessionTimeSource {
    private var value: Duration = .zero
    private var waits: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    func now() -> Duration { value }
    func sleep(until deadline: Duration) async throws {
        if deadline <= value { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { waits[id] = (deadline,c) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waits.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
    func has(_ time: Duration) -> Bool { waits.values.contains { $0.0 == time } }
    func advance() {
        value += .seconds(15)
        for id in waits.filter({ $0.value.0 <= value }).map(\.key) { waits.removeValue(forKey: id)?.1.resume() }
    }
}
private actor UninitializedRadio: BluetoothRadio {
    var waiting: [UUID: CheckedContinuation<Void, any Error>] = [:]
    var calls = 0
    var cancellations = 0
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        calls += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { cancellations += 1; c.resume(throwing: CancellationError()) }
                else { waiting[generation] = c }
            }
        } onCancel: { Task { await self.cancel(generation) } }
    }
    private func cancel(_ id: UUID) {
        guard let c = waiting.removeValue(forKey: id) else { return }; cancellations += 1; c.resume(throwing: CancellationError())
    }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection { throw BluetoothFailure.unavailable }
    func counts() -> (Int, Int) { (calls, cancellations) }
}
@Suite struct ProbeInitializationTests {
    @Test func scanInitializationTimeoutUsesSharedSingleDeadlineAndOneRescan() async throws {
        let clock = ProbeClock(), radio = UninitializedRadio()
        let adapter = ProbeConnectionAdapter(radio: radio, credentials: ProbeCredentials())
        let sessions = try SessionCoordinator(adapter: adapter, clock: clock)
        let task = Task { try await sessions.discover() }; defer { task.cancel() }
        for attempt in 1...2 {
            var registered = false
            for _ in 0..<10000 {
                let counts = await radio.counts(), deadline = await clock.has(.seconds(attempt * 15))
                if counts.0 == attempt && deadline { registered = true; break }; await Task.yield()
            }
            try #require(registered)
            await clock.advance()
        }
        await #expect(throws: ConnectionIssue.scanTimeout) { try await task.value }
        #expect(await sessions.status() == .failed(.scanTimeout))
        #expect(await radio.counts().0 == 2)
        #expect(await clock.now() == .seconds(30))
    }
}

private actor HeldDeadlineClock: ProbeDeadlineClock {
    private var pending: CheckedContinuation<Void, any Error>?
    func wait(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { pending = c }
            }
        } onCancel: { Task { await self.cancel() } }
    }
    private func cancel() { let c = pending; pending = nil; c?.resume(throwing: CancellationError()) }
    func registered() -> Bool { pending != nil }
    func fire() { let c = pending; pending = nil; c?.resume() }
}
private actor LateConnection: BluetoothConnection {
    nonisolated let generation = UUID()
    private(set) var closes = 0
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .notSent }
    func readAuthentication() throws -> BluetoothPacket { throw BluetoothFailure.disconnected }
    func readOnlyWindow(command: UInt16, body: Data) throws -> [Data] { throw BluetoothFailure.disconnected }
    func notices() -> AsyncStream<BluetoothNotice> { AsyncStream { $0.finish() } }
    func close() { closes += 1 }
}
private actor HeldConnectionResult {
    private var pending: CheckedContinuation<any BluetoothConnection, Never>?
    let connection = LateConnection()
    func wait() async -> any BluetoothConnection { await withCheckedContinuation { pending = $0 } }
    func registered() -> Bool { pending != nil }
    func release() { let c = pending; pending = nil; c?.resume(returning: connection) }
}
private actor DeadlineCompletion {
    private(set) var done = false
    func finish() { done = true }
}
private func deadlineEventually(_ condition: @escaping @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<10000 { if await condition() { return true }; await Task.yield() }; return false
}
@Suite struct ProbeDeadlineRegressionTests {
    @Test(arguments: [false, true])
    func expiredOrCancelledCallerDoesNotWaitForOrLeakLateConnect(cancelled: Bool) async throws {
        let clock = HeldDeadlineClock(), operation = HeldConnectionResult(), completion = DeadlineCompletion()
        let task = Task {
            defer { Task { await completion.finish() } }
            return try await probeDeadline(.seconds(30), clock: clock, discard: { await $0.close() }) { await operation.wait() }
        }
        let registered = await deadlineEventually {
            let work = await operation.registered(), timer = await clock.registered(); return work && timer
        }
        try #require(registered)
        if cancelled { task.cancel() } else { await clock.fire() }
        let endedBeforeLateResult = await deadlineEventually { await completion.done }
        #expect(endedBeforeLateResult)
        await operation.release()
        do { _ = try await task.value; Issue.record("An expired acquisition returned a connection") } catch { }
        let discarded = await deadlineEventually { await operation.connection.closes == 1 }
        #expect(discarded)
    }
}

@Suite struct ProbeDeadlineRaceTests {
    @Test func resultTimeoutAndCancellationRaceHasExactlyOneOwner() async throws {
        for iteration in 0..<24 {
            let clock = HeldDeadlineClock(), operation = HeldConnectionResult()
            let task = Task {
                try await probeDeadline(.seconds(30), clock: clock, discard: { await $0.close() }) { await operation.wait() }
            }
            let registered = await deadlineEventually {
                let work = await operation.registered(), timer = await clock.registered(); return work && timer
            }
            try #require(registered)
            async let returned: Void = operation.release()
            async let expired: Void = clock.fire()
            if iteration.isMultiple(of: 2) { task.cancel() }
            _ = await (returned, expired)
            do {
                let acquired = try await task.value
                #expect(await operation.connection.closes == 0)
                await acquired.close() // successful caller owns it, not discard
            } catch { }
            let closed = await deadlineEventually { await operation.connection.closes == 1 }
            #expect(closed)
        }
    }
}
