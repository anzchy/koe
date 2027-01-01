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

    @Test func normalStartUsesTheGivenPlace() async throws {
        let folder = try TestFolder(), model = AppModel(arguments: ["koe"], place: folder.place)
        await model.library.load()
        #expect(model.library.state == .ready && folder.exists(folder.database))
        await model.close()
    }
}
