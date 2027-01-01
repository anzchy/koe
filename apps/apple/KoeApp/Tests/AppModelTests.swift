import Testing
@testable import KoeAppCore

@MainActor @Suite struct AppModelTests {
    @Test func standardStartShowsTheLibrary() {
        let model = AppModel(.standard, library: StubLibrary())
        #expect(model.page == .library)
        #expect(model.library.state == .loading) // not yet known to be empty
        #expect(!model.isDemo)
    }

    @Test func connectOpensTheCardPageAndLibraryCanBeReachedAgain() {
        let model = AppModel(.standard, library: StubLibrary())
        model.connectCard()
        #expect(model.page == .card)
        model.showLibrary()
        #expect(model.page == .library)
    }

    @Test func settingsAreRequestedOnlyOnce() {
        let model = AppModel(AppStart(opensSettings: true), library: StubLibrary())
        #expect(model.takeSettingsRequest())
        #expect(!model.takeSettingsRequest())
        #expect(!AppModel(.standard, library: StubLibrary()).takeSettingsRequest())
    }

    @Test func quittingClosesTheLibrary() async {
        let stub = StubLibrary()
        await AppModel(.standard, library: stub).close()
        #expect(await stub.isClosed)
    }

    // The window can be closed and opened again during a download.
    @Test func earlierDownloadsAreLookedForOnlyOnce() async throws {
        let earlier = try await DownloadFixture(storage: DownloadStorage(policy: { RefusesFirstRegistration($0) }))
        await earlier.download()
        await earlier.perform(.end)
        await earlier.app.close()
        let model = AppModel(.standard, place: earlier.folder.place, controls: nil, sleep: SleepSpy())
        await model.load()
        #expect(model.downloads.recovered == 1 && model.library.count == 1)
        model.downloads.dismissRecovery()
        await model.load()
        #expect(model.downloads.recovered == 0)
        await model.close()
    }

    // Without this the card page could not tell what was downloaded already.
    @Test func cardGetsTheLibraryOfTheApp() async throws {
        let folder = try TestFolder(), arguments = ["koe"]
        let model = AppModel(arguments: arguments, place: folder.place)
        let copies = try #require(model.cardCopies as? LibraryAccess)
        let card = CardModel.from(arguments: arguments, app: model)
        #expect(!card.isDemo && (card.list.copies as? LibraryAccess) === copies)
        await model.close()
    }

    @Test func demoCardGetsTheDemoLibrary() throws {
        let folder = try TestFolder(), arguments = ["koe", "--demo=connect", "--card=connected"]
        let model = AppModel(arguments: arguments, place: folder.place)
        let copies = try #require(model.cardCopies as? DemoLibrary)
        let card = CardModel.from(arguments: arguments, app: model)
        #expect(card.isDemo && (card.list.copies as? DemoLibrary) === copies)
    }

    @Test func normalStartUsesTheGivenPlace() async throws {
        let folder = try TestFolder(), model = AppModel(arguments: ["koe"], place: folder.place)
        await model.library.load()
        #expect(model.library.state == .ready && folder.exists(folder.database))
        await model.close()
    }
}
