import KoeProtocol
import Testing
@testable import KoeAppCore

/// The list read from the simulated card through KoeKit's own connection, paging and checks.
@MainActor @Suite struct CardListCardTests {
    private static let entries: [RecordingEntry] = (0..<12).map { number -> RecordingEntry in
        .synthetic("synthetic-\(number)", time: "202601010800" + (number < 10 ? "0\(number)" : "\(number)"))
    }
    private func card(_ entries: [RecordingEntry] = CardListCardTests.entries, _ fault: DemoRecordings.Fault? = nil) -> DemoCard {
        var card = Synthetic.card
        card.recordings = DemoRecordings(entries: entries, fault: fault)
        return card
    }
    private func connected(_ card: DemoCard, copies: StubCopies = StubCopies()) async -> CardFixture {
        let fixture = await CardFixture(cards: [card], library: copies)
        await fixture.pair()
        fixture.model.list.load()
        await fixture.model.list.settle()
        return fixture
    }

    @Test func connectingAllowsTheWholeListToBeRead() async {
        let fixture = await connected(card())
        let list = fixture.model.list
        #expect(list.state == .complete && list.recordings.count == 12 && list.newCount == 12)
        #expect(fixture.model.connectedCard != nil)
        list.selectAllNew()
        list.refresh()
        await list.settle()
        #expect(list.recordings.count == 12 && list.choice?.entries.count == 12)
    }

    @Test func emptyCardIsConfirmedByTheCard() async {
        let fixture = await connected(card([]))
        #expect(fixture.model.list.state == .complete && fixture.model.list.recordings.isEmpty)
    }

    @Test func missingRowsLeaveThePartThatWasRead() async {
        let fixture = await connected(card(Self.entries, .cutOff))
        #expect(fixture.model.list.state == .failed(.incomplete))
        #expect(fixture.model.list.recordings.count == 10) // two whole pages
        #expect(fixture.model.list.choice == nil && fixture.model.connectedCard != nil)
    }

    @Test func listThatChangesWhileReadingIsToldApart() async {
        let fixture = await connected(card(Self.entries, .changes))
        #expect(fixture.model.list.state == .failed(.changed) && fixture.model.connectedCard != nil)
    }

    // KoeKit ends the connection when the card stops answering.
    @Test func cardThatStopsAnsweringIsNotCalledALostConnection() async {
        let fixture = await connected(card(Self.entries, .silent))
        #expect(await fixture.wait { fixture.model.phase == .problem(.listTimeout) })
        #expect(fixture.model.list.recordings.isEmpty && fixture.model.list.state == .unread)
        await fixture.radio.update { $0.cards[0].recordings.fault = nil }
        fixture.model.perform(CardProblem.listTimeout.action)
        await fixture.model.settle()
        #expect(fixture.model.connectedCard != nil)
        fixture.model.list.load()
        await fixture.model.list.settle()
        #expect(fixture.model.list.state == .complete)
    }

    @Test func oversizedRecordingIsListedAndTheOthersStaySelectable() async {
        let large = RecordingEntry.synthetic("large", bytes: ReceiveLimits.maximumFileBytes + 1)
        let fixture = await connected(card([.synthetic("one"), large]))
        let list = fixture.model.list
        #expect(list.state == .complete && list.recordings.count == 2)
        list.selectAllNew()
        #expect(list.choice?.entries.map(\.originalName) == ["one"])
    }

    @Test func lostConnectionClearsTheListAtOnce() async {
        let fixture = await connected(card())
        fixture.model.list.selectAllNew()
        #expect(fixture.model.list.choice != nil)
        await fixture.radio.dropLinks()
        #expect(await fixture.wait { fixture.model.phase == .problem(.interrupted) })
        #expect(fixture.model.list.recordings.isEmpty && fixture.model.list.choice == nil && !fixture.model.list.canRefresh)
    }

    @Test func disconnectingClearsTheListAndReconnectingReadsItAgain() async {
        let fixture = await connected(card())
        fixture.model.list.selectAllNew()
        fixture.model.disconnect()
        #expect(fixture.model.list.recordings.isEmpty && fixture.model.list.choice == nil)
        await fixture.model.settle()
        await fixture.connect()
        #expect(fixture.model.connectedCard != nil && fixture.model.list.state == .unread)
        fixture.model.list.load()
        await fixture.model.list.settle()
        #expect(fixture.model.list.recordings.count == 12 && fixture.model.list.choice == nil)
    }

    @Test func thousandRecordingsAreListedOnce() async {
        let many = (0..<1_000).map { RecordingEntry.synthetic("synthetic-\($0)") }
        let fixture = await connected(card(many))
        #expect(fixture.model.list.state == .complete)
        #expect(Set(fixture.model.list.recordings.map(\.id)).count == 1_000)
        fixture.model.list.selectAllNew()
        #expect(fixture.model.list.choice?.entries.count == 1_000)
    }
}
