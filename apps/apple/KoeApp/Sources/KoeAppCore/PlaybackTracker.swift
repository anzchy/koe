import Foundation

/// Tells playing, the end and an early stop apart from what the system's player
/// says. It is given the time, so the rules can be checked without any sound.
struct PlaybackTracker: Sendable {
    typealias Instant = SuspendingClock.Instant

    /// A player that says it plays but stands still this long has stopped.
    static let standstill = Duration.seconds(2)
    /// The first sound may take longer, for example with wireless headphones.
    static let slowStart = Duration.seconds(10)
    /// Covers the delay between the sound and its clock.
    private static let endMargin = 0.5
    /// Less is not a movement: a player may round the place it was given.
    private static let smallestStep = 0.05

    private struct Run {
        var rate: Double
        /// The last reading.
        var position: TimeInterval, time: Instant
        /// The last movement.
        var place: TimeInterval, arrival: Instant
        var hasMoved = false
    }
    private enum State { case stopped, playing(Run), ended }
    /// Once stopped or ended it stays so until the next start.
    private var state = State.stopped

    mutating func begin(at position: TimeInterval, rate: Double, now: Instant) {
        state = .playing(Run(rate: rate, position: position, time: now, place: position, arrival: now))
    }

    /// Read the position first: the time so far passed at the old rate.
    mutating func setRate(_ rate: Double, now: Instant) {
        if case .playing(let run) = state { begin(at: run.position, rate: rate, now: now) }
    }

    /// An end stays known.
    mutating func pause() { if case .playing = state { state = .stopped } }

    mutating func reset() { state = .stopped }

    mutating func read(position: TimeInterval, isPlaying: Bool, duration: TimeInterval, now: Instant) -> PlaybackMoment {
        guard case .playing(var run) = state else { return resting }
        guard isPlaying else {
            // It has gone back to 0, so the place has to be worked out.
            let elapsed = run.time.duration(to: now) / .seconds(1)
            return stop(at: run.position + elapsed * run.rate, of: duration)
        }
        // At its end the system's player may keep saying that it plays (seen on macOS 27).
        if position >= duration { return stop(at: position, of: duration) }
        if abs(position - run.place) >= Self.smallestStep {
            run.place = position
            run.arrival = now
            run.hasMoved = true
        } else if run.arrival.duration(to: now) >= (run.hasMoved ? Self.standstill : Self.slowStart) {
            return stop(at: position, of: duration)
        }
        run.position = position
        run.time = now
        state = .playing(run)
        return .at(position)
    }

    private var resting: PlaybackMoment { if case .ended = state { .ended } else { .interrupted } }

    private mutating func stop(at position: TimeInterval, of duration: TimeInterval) -> PlaybackMoment {
        state = position >= duration - Self.endMargin ? .ended : .stopped
        return resting
    }
}
