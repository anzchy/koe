import Foundation
import Testing
@testable import KoeAppCore

@Suite struct RecordingTextTests {
    private let text = RecordingText(timeZone: TimeZone(secondsFromGMT: 8 * 3_600)!)
    // 2026-12-23 17:30:00 +08:00
    private func recording(title: String? = "产品周会", seconds: Int = 2_892, bytes: Int64 = 9_100_000) -> Recording {
        Recording(id: "one", title: title, recordedAt: Date(timeIntervalSince1970: 1_798_018_200), seconds: seconds, byteCount: bytes)
    }

    @Test func untitledRecordingIsNamedByItsTime() {
        #expect(text.title(recording()) == "产品周会")
        #expect(text.title(recording(title: nil)) == "12月23日 17:30 的录音")
        #expect(text.title(recording(title: " \n")) == "12月23日 17:30 的录音")
    }

    @Test(arguments: [(0, "0:00"), (9, "0:09"), (2_892, "48:12"), (3_753, "1:02:33")])
    func durationUsesClockNotation(seconds: Int, expected: String) {
        #expect(text.duration(seconds) == expected)
    }

    @Test func rowAndDetailLines() {
        #expect(text.subtitle(recording()) == "12月23日 17:30 · 48:12")
        #expect(text.details(recording()) == "12月23日 17:30 · 48:12 · 9.1 MB")
        #expect(text.details(recording(bytes: 820_000)).hasSuffix(" · 820 KB"))
    }

    @Test(arguments: [(40, "40秒"), (2_892, "48分钟"), (3_600, "1小时"), (3_753, "1小时2分钟")])
    func rowIsSpokenAsOneSentence(seconds: Int, expected: String) {
        #expect(text.spoken(recording(seconds: seconds)) == "产品周会，12月23日17点30分，" + expected)
    }
}
