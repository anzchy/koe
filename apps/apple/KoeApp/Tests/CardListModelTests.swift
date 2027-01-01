import Foundation
import KoeProtocol
import KoeSession
import Testing
@testable import KoeAppCore

@MainActor @Suite struct CardListModelTests {
    // MARK: What the list says

    @Test func connectingAloneReadsNothing() async {
        let fixture = CardListFixture([.synthetic("one")])
        #expect(!fixture.list.canRefresh)
        fixture.list.refresh()
        fixture.list.begin(with: fixture.card)
        #expect(fixture.list.state == .unread && fixture.list.canRefresh)
        #expect(await fixture.card.reads == 0)
        fixture.list.load()
        fixture.list.load() // the page appeared twice
        await fixture.list.settle()
        #expect(await fixture.card.reads == 1)
    }

    @Test func completeListIsShownNewestFirst() async {
        let fixture = CardListFixture([.synthetic("old", time: "20260101080000"), .synthetic("new", time: "20260601080000")])
        await fixture.open()
        #expect(fixture.list.state == .complete && fixture.list.library == .known)
        #expect(fixture.list.recordings.map(\.entry.originalName) == ["new", "old"])
        #expect(fixture.list.sections.map(\.title) == ["今天", "2026年1月"])
        #expect(fixture.list.message == nil)
    }

    @Test func emptyCardIsNotAProblemAndNeedsNoLibrary() async {
        let fixture = CardListFixture([])
        await fixture.copies.answer(problem: .missing)
        await fixture.open()
        #expect(fixture.list.state == .complete && fixture.list.message?.title == "卡上没有录音")
        #expect(fixture.list.message?.isProblem == false && fixture.list.message?.action == .readAgain)
        #expect(await fixture.copies.asked.isEmpty)
    }

    @Test(arguments: [
        (ListingFailure.protocolFailure(.incompleteList), CardListProblem.incomplete), (.protocolFailure(.invalidList), .incomplete),
        (.unfinishedWindow, .incomplete), (.unverifiedIdentity, .incomplete),
        (.protocolFailure(.timeout), .timeout), (.unknownCount, .timeout),
        (.countChanged, .changed), (.countLimit, .tooMany),
        (.sessionChanged, .interrupted), (.transportFailure, .interrupted), (.invalidated, .interrupted)
    ] as [(ListingFailure, CardListProblem)]) func unfinishedListIsShownButCannotBeSelected(failure: ListingFailure, problem: CardListProblem) async {
        let fixture = CardListFixture([])
        await fixture.card.stopAfter([.synthetic("one"), .synthetic("two")], failure)
        await fixture.open()
        #expect(fixture.list.state == .failed(problem))
        #expect(fixture.list.recordings.count == 2)
        #expect(fixture.list.message?.note.contains("只是一部分") == true)
        fixture.pick("one")
        fixture.list.selectAllNew()
        #expect(fixture.list.selection.isEmpty && fixture.list.choice == nil && fixture.list.newCount == 0)
        // The offered step works.
        await fixture.card.list([.synthetic("one"), .synthetic("two")])
        fixture.list.perform(.readAgain)
        await fixture.list.settle()
        #expect(fixture.list.state == .complete && fixture.list.newCount == 2)
    }

    @Test func refusedReadShowsNoOldRows() async {
        let fixture = CardListFixture([.synthetic("one")])
        await fixture.open()
        await fixture.card.refuse(.sessionChanged)
        await fixture.refresh()
        #expect(fixture.list.state == .failed(.interrupted) && fixture.list.recordings.isEmpty)
    }

    @Test func everyProblemHasItsOwnSentenceAndNoRawTerms() {
        let all = CardListProblem.allCases
        #expect(Set(all.map(\.title)).count == all.count && Set(all.map(\.note)).count == all.count)
        for text in all.map({ $0.title + $0.note }) {
            for word in ["！", "协议", "编号", "error"] { #expect(!text.contains(word)) }
        }
    }

    // MARK: What the library knows

    @Test func onlyMissingCopiesCanBePicked() async {
        let names = CardCopy.allCases.map(\.rawValue)
        let known = Dictionary(uniqueKeysWithValues: CardCopy.allCases.map { ($0.rawValue, $0) })
        let fixture = CardListFixture(names.map { .synthetic($0) }, copies: known)
        await fixture.open()
        fixture.list.selection = Set(fixture.list.recordings.map(\.id))
        #expect(fixture.picked == ["fileMissing", "interrupted", "notDownloaded"])
        fixture.list.selection = []
        fixture.list.selectAllNew()
        #expect(fixture.picked == ["interrupted", "notDownloaded"])
        let texts = fixture.list.recordings.compactMap { fixture.list.status(of: $0) }
        #expect(Set(texts).count == CardCopy.allCases.count)
        #expect(fixture.list.explanations.count == 4) // missing, changed, unsettled and unfinished copies
    }

    @Test(arguments: LibraryProblem.allCases)
    func unreadableLibraryIsNeverShownAsNotDownloaded(problem: LibraryProblem) async {
        let fixture = CardListFixture([.synthetic("one")])
        await fixture.copies.answer(problem: problem)
        await fixture.open()
        #expect(fixture.list.state == .complete && fixture.list.library == .failed(problem))
        #expect(fixture.recording("one")?.copy == nil && fixture.list.newCount == 0)
        let shown = fixture.recording("one").flatMap { fixture.list.status(of: $0) }
        #expect(shown == "下载状态未知")
        fixture.pick("one")
        fixture.list.selectAllNew()
        #expect(fixture.list.choice == nil)
        #expect(fixture.list.message?.action == .checkLibrary)
        // Trying again asks the library only, not the card.
        await fixture.copies.answer(["one": .inLibrary])
        fixture.list.perform(.checkLibrary)
        await fixture.list.settle()
        #expect(fixture.list.library == .known && fixture.recording("one")?.copy == .inLibrary)
        #expect(await fixture.card.reads == 1)
    }

    @Test func withoutALibraryNothingCanBePicked() async {
        let list = CardListModel(copies: nil)
        list.begin(with: StubCard([.synthetic("one")]))
        list.load()
        await list.settle()
        list.selectAllNew()
        #expect(list.library == .failed(.noAccess) && list.choice == nil)
    }

    @Test func rowsAreVisibleButNotSelectableWhileTheLibraryIsChecked() async {
        let fixture = CardListFixture([.synthetic("one")])
        await fixture.copies.holdNextCheck()
        fixture.list.begin(with: fixture.card)
        fixture.list.load()
        while await !fixture.copies.isHolding { await Task.yield() }
        #expect(fixture.list.state == .complete && fixture.list.library == .checking)
        #expect(fixture.list.recordings.count == 1)
        fixture.list.selectAllNew()
        #expect(fixture.list.choice == nil)
        await fixture.copies.release()
        await fixture.list.settle()
        #expect(fixture.list.newCount == 1)
    }

    // An entry the library did not answer for is unknown, not new.
    @Test func unansweredRecordingCannotBePicked() async {
        struct Silent: CardCopySource {
            func copies(of entries: [RecordingEntry], from card: IdentityEvidence) -> [RecordingEntry: CardCopy] { [:] }
        }
        let list = CardListModel(copies: Silent())
        list.begin(with: StubCard([.synthetic("one")]))
        list.load()
        await list.settle()
        list.selectAllNew()
        #expect(list.choice == nil && list.newCount == 0)
    }

    // MARK: Size and time

    @Test func sizeLimitComesFromKoeKitAndIsExplained() async {
        let limit = ReceiveLimits.maximumFileBytes
        let fixture = CardListFixture([.synthetic("most", bytes: limit), .synthetic("more", bytes: limit + 1)])
        await fixture.open()
        #expect(await fixture.copies.asked == ["most"]) // KoeKit refuses the other one as a target
        fixture.pick("most", "more")
        #expect(fixture.picked == ["most"])
        fixture.list.selectAllNew()
        #expect(fixture.picked == ["most"])
        let shown = fixture.recording("more").flatMap { fixture.list.status(of: $0) }
        #expect(shown == "超过大小上限，不能下载")
        // The sizes in the list are in MB too, and the limit is the real one.
        #expect(fixture.list.explanations.contains { $0.contains("上限 134.2 MB") } && !fixture.list.explanations.joined().contains("MiB"))
        #expect(fixture.list.summary == "卡上有 2 条录音，可以下载 1 条。")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [1, 2]) func sizeLimitReadsWellForOneAndForMore(count: Int) async {
        let fixture = CardListFixture((0..<count).map { .synthetic("big-\($0)", bytes: ReceiveLimits.maximumFileBytes + 1) })
        await fixture.open()
        #expect(fixture.list.explanations == ["有 \(count) 条超过大小上限 134.2 MB。koe 还不能下载这么大的录音，原件仍在卡上。"])
    }

    @Test(.timeLimit(.minutes(1))) func summaryCountsWhatCanBeDownloaded() async {
        let names = ["new", "broken", "gone", "here", "open", "changed"]
        let fixture = CardListFixture(names.map { .synthetic($0) }, copies: ["broken": .interrupted, "gone": .fileMissing, "here": .inLibrary,
                                                                             "open": .unsettled, "changed": .needsCheck])
        await fixture.open()
        #expect(fixture.list.summary == "卡上有 6 条录音，可以下载 3 条。")
        fixture.pick("new", "broken", "gone", "here", "open", "changed")
        #expect(fixture.picked.count == 3)
        await fixture.copies.answer(["here": .inLibrary])
        await fixture.card.list([.synthetic("here")])
        await fixture.refresh()
        #expect(fixture.list.summary == "卡上有 1 条录音，没有可以下载的。")
    }

    // #115: the page says above that nothing can be selected.
    @Test(.timeLimit(.minutes(1)), arguments: [ListingFailure.incomplete, .protocolFailure(.timeout)])
    func incompleteListOffersNothingToSelect(failure: ListingFailure) async {
        let entries = [RecordingEntry.synthetic("broken"), .synthetic("gone")]
        let fixture = CardListFixture(entries, copies: ["broken": .interrupted, "gone": .fileMissing])
        await fixture.open()
        #expect(fixture.list.explanations.filter { $0.contains("选择") }.count == 2)
        await fixture.card.stopAfter(entries, failure)
        await fixture.refresh()
        #expect(fixture.list.message?.isProblem == true && fixture.list.explanations.count == 2)
        #expect(!fixture.list.explanations.joined().contains("选择"))
    }

    @Test(arguments: [
        ("20260601120000", nil), ("20260601120500", nil), ("20260601120501", ClockDoubt.ahead), ("20270101000000", .ahead),
        ("20200101000000", nil), ("20191231235959", .tooEarly), ("20000101000000", .tooEarly), ("19700101000000", .tooEarly)
    ] as [(String, ClockDoubt?)])
    func impossibleTimesAreHintedAtAndStaySelectable(time: String, doubt: ClockDoubt?) async {
        let fixture = CardListFixture([.synthetic("one", time: time)])
        await fixture.open()
        #expect(fixture.recording("one")?.clockDoubt == doubt)
        #expect(fixture.list.explanations.isEmpty == (doubt == nil))
        fixture.pick("one")
        #expect(fixture.list.choice?.entries.map(\.recordedTime) == [time]) // never corrected
    }

    // MARK: Selecting

    @Test func choiceHasTheNumberAndTotalSize() async {
        let fixture = CardListFixture([.synthetic("one", bytes: 1_000_000), .synthetic("two", bytes: 2_500_000),
                                       .synthetic("three", bytes: 4_000_000)])
        await fixture.open()
        #expect(fixture.list.choice == nil && fixture.list.selectionText == "没有选择录音")
        fixture.pick("one")
        #expect(fixture.list.choice?.entries.count == 1 && fixture.list.choice?.byteCount == 1_000_000)
        fixture.pick("one", "two")
        #expect(fixture.list.choice?.byteCount == 3_500_000 && fixture.list.selectionText == "已选 2 条 · 3.5 MB")
        fixture.list.selectAllNew()
        #expect(fixture.list.choice?.byteCount == 7_500_000)
    }

    // What the next step receives belongs to the list the user saw.
    @Test func choiceCarriesTheListItWasMadeFrom() async throws {
        let fixture = CardListFixture([.synthetic("one"), .synthetic("two")])
        await fixture.open()
        fixture.pick("two")
        let choice = try #require(fixture.list.choice)
        #expect(choice.snapshot.completeness == .complete && choice.snapshot.entries.count == 2)
        #expect(choice.entries.allSatisfy { choice.snapshot.entries.contains($0) })
    }

    @Test func selectAllNewKeepsWhatWasPickedByHand() async {
        let fixture = CardListFixture([.synthetic("new"), .synthetic("lost")], copies: ["lost": .fileMissing])
        await fixture.open()
        fixture.pick("lost")
        fixture.list.selectAllNew()
        #expect(fixture.picked == ["lost", "new"])
    }

    // MARK: Refreshing

    @Test func refreshKeepsOnlyUnchangedRecordingsSelectedAndAddsNoDuplicates() async {
        let fixture = CardListFixture([.synthetic("same"), .synthetic("longer"), .synthetic("moved"), .synthetic("gone")])
        await fixture.open()
        fixture.pick("same", "longer", "moved", "gone")
        #expect(fixture.picked.count == 4)
        let renumbered = RecordingEntry(index: "9", originalName: "same", recordedTime: "20260101080000", byteCount: 1_000_000)
        await fixture.card.list([.synthetic("longer", bytes: 2_000_000), .synthetic("moved", time: "20260101080001"),
                                 .synthetic("added"), renumbered])
        await fixture.refresh()
        #expect(fixture.list.recordings.count == 4)
        #expect(Set(fixture.list.recordings.map(\.id)).count == 4)
        #expect(fixture.picked == ["same"])
        #expect(fixture.list.choice?.entries == [renumbered]) // the place in the new list
    }

    @Test func recordingDownloadedMeanwhileIsNoLongerSelected() async {
        let fixture = CardListFixture([.synthetic("one"), .synthetic("two")])
        await fixture.open()
        fixture.pick("one", "two")
        await fixture.copies.answer(["one": .inLibrary])
        await fixture.refresh()
        #expect(fixture.picked == ["two"])
    }

    // A failed read says nothing about the recordings, so the choice waits for the next list.
    @Test func selectionReturnsAfterAFailedRefresh() async {
        let fixture = CardListFixture([.synthetic("one"), .synthetic("two")])
        await fixture.open()
        fixture.pick("one")
        await fixture.card.stopAfter([.synthetic("two")], .protocolFailure(.timeout))
        await fixture.refresh()
        #expect(fixture.list.choice == nil && fixture.list.selection.isEmpty)
        await fixture.card.list([.synthetic("one"), .synthetic("two")])
        await fixture.refresh()
        #expect(fixture.picked == ["one"])
    }

    @Test func nothingIsSelectableWhileReadingAndASecondRefreshIsNotStarted() async {
        let fixture = CardListFixture([.synthetic("one")])
        await fixture.open()
        fixture.pick("one")
        await fixture.card.holdNextRead()
        fixture.list.refresh()
        while await !fixture.card.isHolding { await Task.yield() }
        #expect(fixture.list.state == .reading && !fixture.list.canRefresh)
        #expect(fixture.list.recordings.count == 1) // still visible
        #expect(fixture.list.choice == nil && fixture.list.selection.isEmpty)
        fixture.list.refresh()
        await fixture.card.release()
        await fixture.list.settle()
        #expect(await fixture.card.reads == 2)
        #expect(fixture.picked == ["one"])
    }

    @Test func olderLibraryAnswerDoesNotReplaceANewerOne() async {
        let fixture = CardListFixture([.synthetic("one")])
        await fixture.copies.holdNextCheck() // answers "not downloaded"
        fixture.list.begin(with: fixture.card)
        fixture.list.load()
        while await !fixture.copies.isHolding { await Task.yield() }
        await fixture.copies.answer(["one": .inLibrary])
        await fixture.refresh()
        #expect(fixture.recording("one")?.copy == .inLibrary)
        await fixture.copies.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(fixture.recording("one")?.copy == .inLibrary && fixture.list.newCount == 0)
    }

    // MARK: Another connection

    @Test func nothingOfTheOldCardRemains() async {
        let fixture = CardListFixture([.synthetic("one")])
        await fixture.open()
        fixture.pick("one")
        fixture.list.end()
        #expect(fixture.list.recordings.isEmpty && fixture.list.sections.isEmpty && fixture.list.choice == nil)
        #expect(fixture.list.state == .unread && !fixture.list.canRefresh)
        // The next card has an identical recording; it was not chosen there.
        fixture.list.begin(with: StubCard([.synthetic("one")]))
        fixture.list.load()
        await fixture.list.settle()
        #expect(fixture.list.recordings.count == 1 && fixture.list.choice == nil)
    }

    @Test func lateLibraryAnswerAfterDisconnectingIsIgnored() async {
        let fixture = CardListFixture([.synthetic("old")])
        await fixture.copies.holdNextCheck()
        fixture.list.begin(with: fixture.card)
        fixture.list.load()
        while await !fixture.copies.isHolding { await Task.yield() }
        fixture.list.end()
        await fixture.copies.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(fixture.list.recordings.isEmpty && fixture.list.state == .unread && fixture.list.library == .unknown)
    }

    @Test func lateLibraryAnswerForTheOldCardIsIgnored() async {
        // Both cards have an identical recording, so an old answer would fit the new list.
        let fixture = CardListFixture([.synthetic("one")], copies: ["one": .inLibrary])
        await fixture.copies.holdNextCheck()
        fixture.list.begin(with: fixture.card)
        fixture.list.load()
        while await !fixture.copies.isHolding { await Task.yield() }
        await fixture.copies.answer()
        fixture.list.begin(with: StubCard([.synthetic("one")]))
        fixture.list.load()
        await fixture.list.settle()
        await fixture.copies.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(fixture.recording("one")?.copy == .notDownloaded && fixture.list.library == .known)
    }

    @Test func lateListOfTheOldCardIsIgnored() async {
        let fixture = CardListFixture([.synthetic("old")])
        await fixture.card.holdNextRead()
        fixture.list.begin(with: fixture.card)
        fixture.list.load()
        while await !fixture.card.isHolding { await Task.yield() }
        fixture.list.begin(with: StubCard([.synthetic("new")]))
        fixture.list.load()
        await fixture.list.settle()
        await fixture.card.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(fixture.list.recordings.map(\.entry.originalName) == ["new"])
        #expect(fixture.list.state == .complete && fixture.list.library == .known)
    }

    @Test func lateListAfterDisconnectingIsIgnored() async {
        let fixture = CardListFixture([.synthetic("old")])
        await fixture.card.holdNextRead()
        fixture.list.begin(with: fixture.card)
        fixture.list.load()
        while await !fixture.card.isHolding { await Task.yield() }
        fixture.list.end()
        await fixture.card.release()
        for _ in 0..<100 { await Task.yield() }
        #expect(fixture.list.state == .unread && fixture.list.recordings.isEmpty)
    }

    // MARK: Wording

    @Test func rowsNeverShowTheOriginalNameOrTheCard() async throws {
        let fixture = CardListFixture([.synthetic("SYNTHETIC-APP-0001")])
        await fixture.open()
        let recording = try #require(fixture.recording("SYNTHETIC-APP-0001"))
        let text = [recording.title, fixture.list.subtitle(of: recording), fixture.list.spoken(recording), fixture.list.summary].joined()
        #expect(!text.contains("SYNTHETIC"))
        #expect(recording.title == "1月1日 08:00 的录音")
        #expect(fixture.list.subtitle(of: recording) == "1.0 MB · 未下载")
    }

    @Test func spokenRowSaysEverythingItsSymbolsShow() async throws {
        let fixture = CardListFixture([.synthetic("one", time: "20300101080000")], copies: ["one": .inLibrary])
        await fixture.open()
        let spoken = fixture.list.spoken(try #require(fixture.recording("one")))
        #expect(spoken.contains("已在录音库中") && spoken.contains("时间可能不准"))
    }
}
