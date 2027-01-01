import Foundation
@_spi(CardAccess) import KoeSession
import KoeTransport
import os

/// A radio whose connections stop waiting for their own closing after a limit.
///
/// Bluetooth may never say that a connection has ended. Every wait for that goes through
/// `close()` here, so none of them can hold up the end of a batch or of the app. After the
/// limit closing goes on by itself. Until it is done the card is not free: scanning and
/// connecting are refused as busy. Then the radio can be used again without further steps.
///
/// `BluetoothCardAccess` uses one for itself. Share one among several of them, because only
/// this value knows that an earlier one has not let go of the card yet.
public final class LimitedClosingRadio: BluetoothRadio {
    private let base: any BluetoothRadio
    private let limit: Duration
    private let clock: any CardDeadlineClock
    /// The connections that are closing, and whether the limit of each has passed.
    private let closing = OSAllocatedUnfairLock(initialState: [UUID: Bool]())

    /// The limit has to be longer than the 5 s after which `CoreBluetoothRadio` gives up by
    /// itself, so that it counts only if that did not help either. Tests give a `wait`, which
    /// returns when the limit is over.
    ///
    /// Without a `wait` this uses the clock of the other card deadlines. Do not put the real
    /// wait into a default argument: built with Swift 6.3.3, that ended the test process
    /// ("freed pointer was not the last allocation"), most likely when the wait was cancelled.
    /// Why is not known; small programs with similar code did not show it.
    public init(_ base: any BluetoothRadio, limit: Duration = .seconds(10),
                wait: (@Sendable (Duration) async throws -> Void)? = nil) {
        self.base = base; self.limit = limit
        clock = wait.map { LimitClock(sleep: $0) } ?? ContinuousCardDeadlineClock()
    }

    /// Whether a connection was given up that Bluetooth has not closed yet.
    public var isStuck: Bool { closing.withLock { $0.values.contains(true) } }

    public func availability() async -> BluetoothAvailability { await base.availability() }
    public func waitForAuthorization() async throws -> BluetoothAvailability { try await base.waitForAuthorization() }
    public func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        guard !isStuck else { throw BluetoothFailure.busy }
        try await base.scan(generation: generation, report: report)
    }
    public func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        guard !isStuck else { throw BluetoothFailure.busy }
        return LimitedClosingConnection(try await base.connect(id: id, generation: generation), radio: self)
    }
    public func connectionDiagnostic(for generation: UUID) async -> BluetoothConnectionDiagnostic? {
        await base.connectionDiagnostic(for: generation)
    }

    /// Returns `false` when the limit has passed and the connection is not closed yet.
    fileprivate func close(_ connection: any BluetoothConnection) async -> Bool {
        let id = UUID(), states = closing
        states.withLock { $0[id] = false }
        let closed = Task {
            await connection.close()
            states.withLock { $0[id] = nil }
        }
        _ = try? await cardDeadline(limit, clock: clock) { await closed.value }
        return states.withLock { states in
            guard states[id] != nil else { return true }
            states[id] = true
            return false
        }
    }
}

private struct LimitClock: CardDeadlineClock {
    let sleep: @Sendable (Duration) async throws -> Void
    func wait(_ duration: Duration) async throws { try await sleep(duration) }
}

private final class LimitedClosingConnection: BluetoothConnection {
    private struct State: Sendable {
        var closing: Task<Void, Never>?
        var isGivenUp = false
        /// The requests that wait for an answer.
        var waiting: [UUID: @Sendable () -> Void] = [:]
    }
    private let base: any BluetoothConnection
    private let radio: LimitedClosingRadio
    private let state = OSAllocatedUnfairLock(initialState: State())
    init(_ base: any BluetoothConnection, radio: LimitedClosingRadio) { self.base = base; self.radio = radio }

    var generation: UUID { base.generation }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome { try await base.writeAuthentication(bytes) }
    func readAuthentication() async throws -> BluetoothPacket { try await base.readAuthentication() }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try await untilGivenUp { [base] in try await base.readOnlyWindow(command: command, body: body) }
    }
    func readOnlyWindow(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply {
        try await untilGivenUp { [base] in try await base.readOnlyWindow(command: command, body: body, until: isComplete) }
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        try await untilGivenUp { [base] in try await base.download(request) }
    }
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart {
        try await untilGivenUp { [base] in try await base.download(request, onSubmitted: onSubmitted) }
    }
    func hotspotLink() async throws -> any HotspotLink { try await untilGivenUp { [base] in try await base.hotspotLink() } }
    func notices() async -> AsyncStream<BluetoothNotice> { await base.notices() }

    /// Every caller waits for the same closing, and so for one limit at most. A cancelled
    /// caller waits as well.
    func close() async {
        let closing = state.withLock { state in
            if let closing = state.closing { return closing }
            let closing = Task { [radio, base, state = self.state] in
                guard await !radio.close(base) else { return }
                let waiting = state.withLock { state in
                    state.isGivenUp = true
                    defer { state.waiting = [:] }
                    return Array(state.waiting.values)
                }
                for giveUp in waiting { giveUp() }
            }
            state.closing = closing
            return closing
        }
        await closing.value
    }

    /// Closing also ends a request that is still waiting. If closing gets stuck, nobody would
    /// answer that request any more, so it fails here.
    private func untilGivenUp<Value: Sendable>(_ request: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let id = UUID(), state = state
        let work = Task { try await request() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
                let waiter = OSAllocatedUnfairLock<CheckedContinuation<Value, any Error>?>(initialState: continuation)
                let answer: @Sendable (Result<Value, any Error>) -> Void = { result in
                    let first = waiter.withLock { waiter in
                        defer { waiter = nil }
                        return waiter
                    }
                    first?.resume(with: result)
                }
                let giveUp: @Sendable () -> Void = { answer(.failure(BluetoothFailure.disconnected)) }
                let isGivenUp = state.withLock { state in
                    if !state.isGivenUp { state.waiting[id] = giveUp }
                    return state.isGivenUp
                }
                Task {
                    let result = await work.result
                    state.withLock { $0.waiting[id] = nil }
                    answer(result)
                }
                if isGivenUp { giveUp() }
            }
        } onCancel: { work.cancel() }
    }
}
