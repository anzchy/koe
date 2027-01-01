import Testing
@testable import KoeAppCore

@MainActor @Suite struct CardListDemoTests {
    private func open(_ name: String) async -> CardListModel {
        let arguments = ["koe", "--demo=connect", "--card=connected", "--list=" + name]
        let library = DemoContent.library(arguments: arguments)
        let model = CardModel.from(arguments: arguments, copies: library)
        #expect(model.isDemo && model.connectedCard != nil)
        model.list.load()
        await model.list.settle()
        return model.list
    }

    @Test func everyStateCanBeLookedAt() async {
        #expect(await open("empty").message?.title == "卡上没有录音")
        #expect(await open("incomplete").state == .failed(.incomplete))
        #expect(await open("timeout").state == .failed(.timeout))
        #expect(await open("changed").state == .failed(.changed))
        #expect(await open("unavailable").library == .failed(.inUse))
        #expect(await open("many").recordings.count == 1_000)
    }

    @Test func mixedListHasEveryDownloadState() async {
        let list = await open("mixed")
        #expect(list.state == .complete && list.library == .known)
        #expect(Set(list.recordings.compactMap(\.copy)) == Set(CardCopy.allCases))
        list.selectAllNew()
        #expect(list.choice != nil)
    }

    @Test func limitsAndTimesCanBeLookedAt() async {
        #expect(await open("large").recordings.contains(where: \.isTooLarge))
        #expect(Set(await open("clock").recordings.compactMap(\.clockDoubt)) == [.ahead, .tooEarly])
    }
}
