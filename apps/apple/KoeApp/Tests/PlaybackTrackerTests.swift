import Foundation
import Testing
@testable import KoeAppCore

/// End, early stop and standstill, with made-up times. Nothing plays or waits.
@Suite struct PlaybackTrackerTests {
    private let start = SuspendingClock().now

    private func tracker(from position: TimeInterval, rate: Double = 1) -> PlaybackTracker {
        var tracker = PlaybackTracker()
        tracker.begin(at: position, rate: rate, now: start)
        return tracker
    }
    /// What a recording of 100 seconds is found to do, `time` seconds after the start.
    private func read(_ tracker: inout PlaybackTracker, _ position: TimeInterval, isPlaying: Bool = true, after time: Double) -> PlaybackMoment {
        tracker.read(position: position, isPlaying: isPlaying, duration: 100, now: start.advanced(by: .seconds(time)))
    }

    @Test(arguments: [(99.0, 1.0, 1.0, true), (97, 1.5, 2, true), (30, 0.25, 2, false)])
    func endAndEarlyStopAreToldApart(last: TimeInterval, elapsed: Double, rate: Double, isEnd: Bool) {
        var tracker = tracker(from: last, rate: rate)
        // A player that has stopped is back at 0.
        #expect(read(&tracker, 0, isPlaying: false, after: elapsed) == (isEnd ? .ended : .interrupted))
    }

    // The system's player may keep saying that it plays.
    @Test func theEndCanBeReadAgainUntilTheNextStart() {
        var tracker = tracker(from: 99)
        #expect(read(&tracker, 100, after: 1) == .ended)
        #expect(read(&tracker, 100, isPlaying: false, after: 1.1) == .ended)
        tracker.pause()
        #expect(read(&tracker, 0, isPlaying: false, after: 1.2) == .ended)
        tracker.begin(at: 10, rate: 1, now: start.advanced(by: .seconds(2)))
        #expect(read(&tracker, 10.2, after: 2.2) == .at(10.2))
        tracker.pause()
        #expect(read(&tracker, 10.2, isPlaying: false, after: 2.3) == .interrupted)
    }

    // At 2× it ran from 98 to the end in a second; at 0.75× it would not have.
    @Test func aLowerRateDoesNotChangeHowItEnded() {
        var tracker = tracker(from: 98, rate: 2)
        #expect(read(&tracker, 0, isPlaying: false, after: 1) == .ended)
        tracker.setRate(0.75, now: start.advanced(by: .seconds(1)))
        #expect(read(&tracker, 0, isPlaying: false, after: 1.25) == .ended)
    }

    // Time that passes after an early stop does not turn it into an end.
    @Test func anEarlyStopStaysOne() {
        var tracker = tracker(from: 30)
        #expect(read(&tracker, 0, isPlaying: false, after: 0.25) == .interrupted)
        #expect(read(&tracker, 0, isPlaying: false, after: 90) == .interrupted)
    }

    @Test(arguments: [(50.0, PlaybackMoment.interrupted), (99.8, .ended)])
    func standingStillIsNotPlaying(place: TimeInterval, expected: PlaybackMoment) {
        var tracker = tracker(from: place - 1)
        #expect(read(&tracker, place, after: 1) == .at(place))
        #expect(read(&tracker, place, after: 2.9) == .at(place))
        #expect(read(&tracker, place, after: 3) == expected)
        #expect(read(&tracker, place, after: 3.1) == expected)
    }

    // Wireless headphones may need seconds before the first sound.
    @Test func aSlowStartIsNotAStandstill() {
        var tracker = tracker(from: 50)
        for time in [0.25, 2.5, 5, 9.9] { #expect(read(&tracker, 50, after: time) == .at(50)) }
        #expect(read(&tracker, 50.2, after: 10.1) == .at(50.2))
        var silent = self.tracker(from: 50)
        #expect(read(&silent, 50, after: 10) == .interrupted)
    }

    @Test func movingAndChangingTheRateStartTheWaitAgain() {
        var moved = tracker(from: 50), faster = moved
        #expect(read(&moved, 51, after: 1) == .at(51))
        #expect(read(&faster, 51, after: 1) == .at(51))
        let later = start.advanced(by: .seconds(2.5))
        moved.begin(at: 20, rate: 1, now: later)
        faster.setRate(2, now: later)
        #expect(read(&moved, 20, after: 5) == .at(20))
        #expect(read(&faster, 51, after: 5) == .at(51))
    }

    @Test func slowPlayingIsNotAStandstill() {
        var tracker = tracker(from: 0, rate: 0.75)
        for step in 1...40 {
            let time = Double(step) * 0.25
            #expect(read(&tracker, time * 0.75, after: time) == .at(time * 0.75))
        }
    }
}
