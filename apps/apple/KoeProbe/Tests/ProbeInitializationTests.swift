import Foundation
import Testing
import KoeSession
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
