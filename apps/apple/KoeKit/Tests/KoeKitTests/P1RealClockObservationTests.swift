import Foundation
import Testing
import KoeTestSupport

@Suite struct P1RealClockObservationTests {
    @Test func atomicBoundaryFreezesOnlyEventsThatWereActuallyRecorded() throws {
        let recorder = TimerDiagnosticRecorder()
        recorder.record(.waitStarted)
        recorder.record(.sleepEntered, logical: .milliseconds(50))
        let snapshot = recorder.snapshot(ending: .waitFailed)
        recorder.record(.endEntered)
        #expect(snapshot.events.map(\.stage) == [.waitStarted, .sleepEntered, .waitFailed])
        #expect(snapshot.dropped == 0)
        let encoded = try RealClockObservationWindow(snapshot, outcome: .watchdog).encoded()
        let value = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(value["outcome"] as? String == "watchdog")
        #expect(value["method"] as? String == "realClockFiresWithoutAnyManualAdvance")
        #expect((value["events"] as? [[String: Any]])?.count == 3)
    }

    @Test func wirePreservesOneAttosecondDifferenceWithoutAClockSubstitute() throws {
        let recorder = TimerDiagnosticRecorder()
        recorder.record(.sleepEntered, logical: Duration(secondsComponent: 0, attosecondsComponent: 50_000_000_000_000_000))
        recorder.record(.clockRead, logical: Duration(secondsComponent: 0, attosecondsComponent: 49_999_999_999_999_999))
        recorder.record(.waitStarted)
        let value = RealClockObservationWindow(recorder.snapshot(ending: .waitFailed), outcome: .watchdog)
        let decoded = try #require(JSONSerialization.jsonObject(with: value.encoded()) as? [String: Any])
        let events = try #require(decoded["events"] as? [[String: Any]])
        let first = try #require(events[0]["logical"] as? [String: Any])
        let second = try #require(events[1]["logical"] as? [String: Any])
        #expect((first["attoseconds"] as? NSNumber)?.int64Value == 50_000_000_000_000_000)
        #expect((second["attoseconds"] as? NSNumber)?.int64Value == 49_999_999_999_999_999)
    }

    @Test func overflowIsExplicitAndBoundedRatherThanClaimingCompleteEvidence() throws {
        let recorder = TimerDiagnosticRecorder()
        for _ in 0..<TimerDiagnosticRecorder.capacity + 2 { recorder.record(.clockRead, logical: .zero) }
        let snapshot = recorder.snapshot(ending: .waitFailed)
        let value = RealClockObservationWindow(snapshot, outcome: .watchdog)
        #expect(snapshot.events.count == TimerDiagnosticRecorder.capacity)
        #expect(snapshot.dropped == 3)
        #expect(value.events.count == 64)
        #expect(value.dropped == 963)
        #expect(try value.encoded().count <= 32768)
    }
}
