#if DEBUG
import Foundation

/// How a demo page starts: what is selected, where, and whether it plays.
struct DemoPlayback: Sendable {
    var selection: Recording.ID
    var position: TimeInterval = 0
    var plays = false
}

/// Counts time like a player. Opens no file and makes no sound.
actor DemoPlaybackEngine: PlaybackEngine {
    /// Any path that ends in this name cannot be played.
    static let undecodable = "undecodable"
    private static let length: TimeInterval = 2_892

    private var position: TimeInterval = 0
    private var rate = 1.0
    private var started: SuspendingClock.Instant?

    func open(_ file: URL) throws -> TimeInterval {
        close()
        if file.lastPathComponent == Self.undecodable { throw PlaybackProblem.undecodable }
        return Self.length
    }

    func play(from position: TimeInterval, rate: Double) {
        self.position = position
        self.rate = rate
        started = .now
    }

    func pause() -> PlaybackMoment {
        let moment = status()
        started = nil
        return moment
    }

    func setRate(_ rate: Double) {
        if case .at(let now) = status() { play(from: now, rate: rate) }
    }

    func status() -> PlaybackMoment {
        guard let started else { return .interrupted }
        let now = position + started.duration(to: .now) / .seconds(1) * rate
        return now < Self.length ? .at(now) : .ended
    }

    func close() { started = nil }
}
#endif
