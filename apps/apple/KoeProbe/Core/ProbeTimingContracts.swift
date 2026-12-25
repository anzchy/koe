import Foundation
import KoeDownload

// Optional native hook. The coordinator sets an opaque item/attempt scope before
// calling a provider; providers may record their actual discovery/auth/connection
// stages in the SAME recorder/clock. No phase is synthesized when unimplemented.
public protocol ProbeTimingContext: Sendable {
    func useTimingScope(_ scope: ProbeTimingScope) async
}

public enum ProbeTimingPhase: String, Sendable {
    case queued, discovery, authorizationWait, connection, authentication, listRead
    case firstByteWait, receiving, validationAndSave, retentionReview, reconnect, requestToSaved, batchEndToEnd
}
public enum ProbeTimingScope: Equatable, Hashable, Sendable { case batch, item(UUID), attempt(UUID) }
public struct ProbeTimingInterval: Equatable, Sendable {
    public let id: UUID
    public let scope: ProbeTimingScope
    public let phase: ProbeTimingPhase
    public let began: Duration
    public let ended: Duration
    public let succeeded: Bool?
    public var duration: Duration { ended - began }
    public init(id: UUID = UUID(), scope: ProbeTimingScope, phase: ProbeTimingPhase, began: Duration, ended: Duration, succeeded: Bool? = nil) {
        self.succeeded = succeeded
        self.id = id; self.scope = scope; self.phase = phase; self.began = began; self.ended = ended
    }
}
public struct ProbeTransferTiming: Sendable {
    public let itemID: UUID
    public let requestedAt: Duration
    public let firstEffectiveByteAt: Duration?
    public let lastEffectiveByteAt: Duration?
    public let savedAt: Duration?
    public let endedAt: Duration
    public let effectiveBytes: UInt64
    // Validated byte-accounting observation boundaries, not hardware radio timestamps.
    // savedAt is the core saved-report confirmation AFTER the end/isolation barrier;
    // request-to-saved rates include that confirmation, not an invented fsync instant.
    public var receivingBytesPerSecond: Double? {
        guard let a = firstEffectiveByteAt, let b = lastEffectiveByteAt else { return nil }
        return ProbeTimingMath.rate(bytes: effectiveBytes, began: a, ended: b)
    }
    public var requestToSavedBytesPerSecond: Double? {
        guard let savedAt else { return nil }; return ProbeTimingMath.rate(bytes: effectiveBytes, began: requestedAt, ended: savedAt)
    }
}
public enum ProbeTimingMath {
    public static func rate(bytes: UInt64, began: Duration, ended: Duration) -> Double? {
        guard bytes > 0, began >= .zero, ended > began else { return nil }
        let value = (ended - began).components
        let seconds = Double(value.seconds) + Double(value.attoseconds) / 1e18
        guard seconds > 0, seconds.isFinite else { return nil }
        let rate = Double(bytes) / seconds
        return rate.isFinite ? rate : nil
    }
}
public actor ProbeTimingRecorder {
    private let clock: any DownloadClock
    private var intervals: [ProbeTimingInterval] = []
    private var transfers: [ProbeTransferTiming] = []
    private var associations: [UUID: UUID] = [:]
    public init(clock: any DownloadClock) { self.clock = clock }
    public func now() async -> Duration { await clock.elapsed() }
    // Feed native discovery/authorization/connection/authentication timestamps
    // explicitly using the same monotonic clock. Missing phases remain missing,
    // not fabricated as zero. A shared stage id can only be recorded once.
    public func record(_ interval: ProbeTimingInterval) throws {
        guard interval.began >= .zero, interval.ended >= interval.began else { throw ProbeBatchIssue.invalidTiming }
        if let prior = intervals.first(where: { $0.id == interval.id }) {
            guard prior == interval else { throw ProbeBatchIssue.invalidTiming }; return
        }
        intervals.append(interval)
    }
    public func records() -> [ProbeTimingInterval] { intervals }
    public func transferRecords() -> [ProbeTransferTiming] { transfers }
    public func attempts() -> [UUID: UUID] { associations }
    public func connectionCounts() -> (attempts: Int, failed: Int?)? {
        let measured = intervals.filter { $0.phase == .connection }
        guard !measured.isEmpty else { return nil }
        return (measured.count, measured.allSatisfy { $0.succeeded != nil } ? measured.filter { $0.succeeded == false }.count : nil)
    }
    func associate(attempt: UUID, item: UUID) { associations[attempt] = item }
    func append(_ transfer: ProbeTransferTiming) { transfers.append(transfer) }
}
