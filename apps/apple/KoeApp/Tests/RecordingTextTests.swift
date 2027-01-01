import Foundation
import Testing
@testable import KoeAppCore

@Suite struct RecordingTextTests {
    private let text = RecordingText()
    private func recording(title: String? = "产品周会", time: String = "20261223173000", seconds: Int? = 2_892,
                           bytes: Int64 = 9_100_000, file: Recording.File = .present) -> Recording {
        Recording(id: "one", title: title, recordedAt: CardTime.date(time), seconds: seconds, byteCount: bytes, file: file)
    }

    @Test func untitledRecordingIsNamedByItsTime() {
        #expect(text.title(recording()) == "产品周会")
        #expect(text.title(recording(title: nil)) == "12月23日 17:30 的录音")
        #expect(text.title(recording(title: " \n")) == "12月23日 17:30 的录音")
        #expect(text.title(recording(title: nil, time: "")) == "未命名的录音")
    }

    @Test(arguments: [(0, "0:00"), (9, "0:09"), (2_892, "48:12"), (3_753, "1:02:33")])
    func durationUsesClockNotation(seconds: Int, expected: String) {
        #expect(text.duration(seconds) == expected)
    }

    @Test func rowAndDetailLines() {
        #expect(text.subtitle(recording()) == "12月23日 17:30 · 48:12")
        #expect(text.details(recording()) == "2026年12月23日 17:30 · 48:12 · 9.1 MB")
        // The library does not store a duration, so a real row shows the size.
        #expect(text.subtitle(recording(seconds: nil)) == "12月23日 17:30 · 9.1 MB")
        #expect(text.details(recording(seconds: nil, bytes: 820_000)) == "2026年12月23日 17:30 · 820 KB")
        #expect(text.subtitle(recording(time: "", seconds: nil)) == "时间未知 · 9.1 MB")
    }

    @Test(arguments: [(0, "0 KB"), (1, "1 KB"), (499, "1 KB"), (1_499, "1 KB"), (1_500, "2 KB")] as [(Int64, String)])
    func onlyAnEmptyFileHasNoSize(bytes: Int64, expected: String) {
        #expect(text.subtitle(recording(seconds: nil, bytes: bytes)) == "12月23日 17:30 · " + expected)
    }

    @Test func fileStatesAreNamedInTheRowAndExplainedInTheDetail() {
        #expect(text.subtitle(recording(file: .missing)) == "12月23日 17:30 · 文件缺失")
        #expect(text.subtitle(recording(file: .needsReview)) == "12月23日 17:30 · 待核对")
        #expect(text.fileAdvice(.present) == nil)
        #expect(text.fileAdvice(.missing) != nil && text.fileAdvice(.needsReview) != nil)
    }

    @Test(arguments: [(40, "40秒"), (2_892, "48分钟"), (3_600, "1小时"), (3_753, "1小时2分钟"), (nil, "9.1 MB")] as [(Int?, String)])
    func rowIsSpokenAsOneSentence(seconds: Int?, expected: String) {
        #expect(text.spoken(recording(seconds: seconds)) == "产品周会，12月23日17点30分，" + expected)
        #expect(text.spoken(recording(seconds: seconds, file: .missing)) == "产品周会，12月23日17点30分，\(expected)，文件缺失")
    }
}
