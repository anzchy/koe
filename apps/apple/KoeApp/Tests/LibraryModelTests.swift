import Foundation
import Testing
@testable import KoeAppCore

@MainActor @Suite struct LibraryModelTests {
    @Test func loadingEmptyAndListedAreDifferentStates() async {
        let stub = StubLibrary(), model = LibraryModel(stub)
        #expect(model.state == .loading && model.count == nil)
        await model.load()
        #expect(model.state == .ready && model.count == 0)
        await stub.answer([.synthetic("one")])
        await model.load()
        #expect(model.state == .ready && model.count == 1)
    }

    @Test(arguments: LibraryProblem.allCases) func everyProblemIsShownInsteadOfAnEmptyLibrary(problem: LibraryProblem) async {
        let stub = StubLibrary([.synthetic("one")]), model = LibraryModel(stub)
        await model.load()
        await stub.answer(problem: problem)
        await model.load()
        #expect(model.state == .failed(problem) && model.count == nil && model.groups.isEmpty)
        #expect(model.folder != nil)
        await stub.answer([.synthetic("one")])
        await model.load()
        #expect(model.state == .ready && model.count == 1 && model.folder == nil)
    }

    @Test func selectionResolvesOnlyListedRecordings() async {
        let model = LibraryModel(StubLibrary([.synthetic("one")]))
        await model.load()
        #expect(model.selectedRecording == nil) // nothing is chosen for the user
        model.selection = "one"
        #expect(model.selectedRecording?.id == "one")
        model.selection = "gone"
        #expect(model.selectedRecording == nil)
    }

    @Test(arguments: [("  新标题\n", "新标题"), (" \n", nil)] as [(String, String?)])
    func titleIsTrimmedAndAnEmptyOneRestoresTheDefault(typed: String, expected: String?) async {
        let model = LibraryModel(StubLibrary([.synthetic("one", title: "旧标题")]))
        await model.load()
        #expect(await model.rename("one", to: typed))
        #expect(model.groups.flatMap(\.recordings).map(\.title) == [expected])
    }

    @Test func unchangedTitleIsNotWritten() async {
        let stub = StubLibrary([.synthetic("one", title: "标题")]), model = LibraryModel(stub)
        await model.load()
        #expect(await model.rename("one", to: "标题 "))
        #expect(await stub.writes == 0)
    }

    @Test func refusedTitleIsReportedAndTheOldOneStays() async {
        let stub = StubLibrary([.synthetic("one", title: "旧标题")]), model = LibraryModel(stub)
        await model.load()
        await stub.refuseTitles()
        #expect(await !model.rename("one", to: "新标题"))
        #expect(model.state == .ready && model.groups.first?.recordings.first?.title == "旧标题")
    }

    // The title was stored and only reading it back failed.
    @Test func titleStoredDespiteAFailureCountsAsSaved() async {
        let stub = StubLibrary([.synthetic("one", title: "旧标题")]), model = LibraryModel(stub)
        await model.load()
        await stub.failAfterStoringTitles()
        #expect(await model.rename("one", to: "新标题"))
        #expect(model.groups.first?.recordings.first?.title == "新标题")
    }

    // A slow read that started before the title was changed must not undo it.
    @Test func olderReadDoesNotReplaceANewerOne() async {
        let stub = StubLibrary([.synthetic("one", title: "旧标题")]), model = LibraryModel(stub)
        await model.load()
        await stub.holdNextRead()
        let slow = Task { await model.load() }
        while await !stub.isHolding { await Task.yield() }
        #expect(await model.rename("one", to: "新标题"))
        await stub.release()
        await slow.value
        #expect(model.groups.first?.recordings.first?.title == "新标题")
    }

    @Test func finderTargetOrAnExplanation() async {
        let stub = StubLibrary([.synthetic("one")]), model = LibraryModel(stub)
        await model.load()
        #expect(await model.revealTarget(for: "one") == .file(URL(filePath: "/synthetic/one")))
        #expect(model.notice == nil)
        #expect(await model.revealTarget(for: "gone") == nil)
        #expect(model.notice != nil)
        await stub.answer(problem: .missing)
        #expect(await model.revealTarget(for: "one") == nil)
        #expect(model.state == .failed(.missing))
    }
}

@Suite struct LibraryProblemTests {
    @Test(arguments: LibraryProblem.allCases) func eachProblemHasItsOwnPlainWording(problem: LibraryProblem) {
        #expect(!problem.title.isEmpty && !problem.advice.isEmpty)
        #expect(LibraryProblem.allCases.filter { $0.title == problem.title }.count == 1)
        for word in ["数据库", "SQLite", "libraryID", "路径", "编号", "！"] {
            #expect(!(problem.title + problem.advice).contains(word))
        }
    }
}

@Suite struct RecordingGroupTests {
    // Thursday 2026-12-31 15:00, the card's own clock.
    private let now = CardTime.date("20261231150000")!
    private func titles(_ times: [String?]) -> [String] {
        RecordingGroup.groups(of: times.enumerated().map { .synthetic("\($0.offset)", time: $0.element) }, now: now).map(\.title)
    }

    @Test(arguments: [
        ("20270101000000", "日期晚于今天"), ("20261231235959", "今天"), ("20261231000000", "今天"), ("20261230235959", "昨天"),
        ("20261229120000", "本周"), ("20261228000000", "本周"), ("20261227235959", "2026年12月"), ("20251231120000", "2025年12月")
    ]) func dayDecidesTheGroup(time: String, title: String) {
        #expect(titles([time]) == [title])
    }

    @Test func yesterdayWinsOverLastWeekOnAMonday() {
        let groups = RecordingGroup.groups(of: [.synthetic("one", time: "20261227120000")], now: CardTime.date("20261228090000")!)
        #expect(groups.map(\.title) == ["昨天"])
    }

    @Test func orderIsKeptAndUnknownTimesComeLast() {
        let recordings: [Recording] = [.synthetic("a", time: nil), .synthetic("b", time: "20261231100000"),
                                       .synthetic("c", time: "20261231090000"), .synthetic("d", time: "20261101090000")]
        let groups = RecordingGroup.groups(of: recordings, now: now)
        #expect(groups.map(\.title) == ["今天", "2026年11月", "时间未知"])
        #expect(groups.map { $0.recordings.map(\.id) } == [["b", "c"], ["d"], ["a"]])
    }

    @Test func cardTimeAcceptsBothStoredFormsOnly() {
        #expect(CardTime.date("20261223173000") == CardTime.date("2026-12-23 17:30:00"))
        #expect(CardTime.date("20261223173000") == Date(timeIntervalSince1970: 1_798_018_200 + 8 * 3_600))
        for text in ["", "2026", "20261323173000", "20260230120000", "20261223250000", "synthetic"] { #expect(CardTime.date(text) == nil) }
    }

    // Recording times have no zone, so "now" is compared as the local clock shows it.
    @Test func nowIsReadFromTheLocalClock() {
        let shanghai = TimeZone(secondsFromGMT: 8 * 3_600)!
        #expect(CardTime.now(Date(timeIntervalSince1970: 1_798_018_200), in: shanghai) == CardTime.date("20261223173000"))
    }
}
