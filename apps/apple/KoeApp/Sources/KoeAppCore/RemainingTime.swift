import Foundation
import Observation

/// Estimates the time left for one recording, and stays silent without good reason:
/// at least 3 seconds and 64 KB of accepted data, and progress within the last seconds.
struct RemainingTime: Sendable {
    static let minimumTime = Duration.seconds(3)
    static let minimumBytes: UInt64 = 64 * 1_024
    /// Without new data for this long, the speed says nothing about now.
    static let freshness = Duration.seconds(3)
    /// The speed is taken from this much of the recent past.
    static let window = Duration.seconds(10)

    private struct Sample { let bytes: UInt64, time: Duration }
    private var first: Sample?
    private var recent: [Sample] = []

    mutating func add(_ bytes: UInt64, at time: Duration) {
        guard bytes > recent.last?.bytes ?? 0 else { return } // no progress
        let sample = Sample(bytes: bytes, time: time)
        if first == nil { first = sample }
        recent.append(sample)
        while recent.count > 2, time - recent[0].time > Self.window { recent.removeFirst() }
    }

    func estimate(target: UInt64, now: Duration) -> Duration? {
        guard let first, let start = recent.first, let last = recent.last, last.bytes < target,
              last.time - first.time >= Self.minimumTime, last.bytes >= Self.minimumBytes,
              now - last.time <= Self.freshness else { return nil }
        let seconds = (last.time - start.time) / .seconds(1)
        guard seconds > 0 else { return nil }
        let speed = Double(last.bytes - start.bytes) / seconds
        guard speed > 0 else { return nil }
        return .seconds((Double(target - last.bytes) / speed).rounded(.up))
    }
}

/// The bytes of the recording that is being received. Kept apart from `DownloadModel`,
/// so that a change here redraws only the progress and not a list of recordings.
@MainActor @Observable public final class DownloadProgress {
    public private(set) var received: UInt64 = 0
    public private(set) var target: UInt64 = 0
    /// `nil` while it is not known.
    public private(set) var remaining: Duration?

    @ObservationIgnored private var estimate = RemainingTime()
    @ObservationIgnored private let now: @Sendable () -> Duration
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(now: @escaping @Sendable () -> Duration = DownloadProgress.clock()) { self.now = now }

    nonisolated static func clock() -> @Sendable () -> Duration {
        let start = ContinuousClock.now
        return { start.duration(to: .now) }
    }

    func begin(_ target: UInt64) {
        end()
        self.target = target
        received = 0
        estimate = RemainingTime()
    }

    func add(_ bytes: UInt64) {
        guard bytes != received else { return }
        received = bytes
        estimate.add(bytes, at: now())
        update()
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.update()
            }
        }
    }

    /// An estimate also has to disappear when nothing arrives any more.
    func update() {
        let value = estimate.estimate(target: target, now: now())
        if value != remaining { remaining = value }
    }

    func end() {
        ticker?.cancel()
        ticker = nil
        remaining = nil
    }

    #if DEBUG
    func show(received: UInt64, of target: UInt64, remaining: Duration?) {
        end()
        self.target = target
        self.received = received
        self.remaining = remaining
    }
    #endif
}
