import Foundation
import Testing
@testable import KoeAppCore

@MainActor @Suite struct AppModelTests {
    private func recording(_ id: String, at seconds: TimeInterval) -> Recording {
        Recording(id: id, title: nil, recordedAt: Date(timeIntervalSince1970: seconds), seconds: 60, byteCount: 1_000)
    }

    @Test func standardStartShowsAnEmptyLibrary() {
        let model = AppModel(.standard)
        #expect(model.page == .library)
        #expect(model.recordings.isEmpty && model.libraryIsEmpty)
        #expect(model.selectedRecording == nil)
        #expect(!model.isDemo)
    }

    @Test func connectOpensTheCardPageAndLibraryCanBeReachedAgain() {
        let model = AppModel(.standard)
        model.connectCard()
        #expect(model.page == .card)
        model.showLibrary()
        #expect(model.page == .library)
    }

    @Test func recordingsAreNewestFirst() {
        let model = AppModel(AppStart(recordings: [recording("old", at: 1), recording("new", at: 3), recording("middle", at: 2)]))
        #expect(model.recordings.map(\.id) == ["new", "middle", "old"])
        #expect(!model.libraryIsEmpty)
    }

    @Test func selectionResolvesOnlyListedRecordings() {
        let model = AppModel(AppStart(recordings: [recording("one", at: 1)]))
        #expect(model.selectedRecording == nil) // nothing is chosen for the user
        model.selection = "one"
        #expect(model.selectedRecording?.id == "one")
        model.selection = "gone"
        #expect(model.selectedRecording == nil)
    }

    @Test func settingsAreRequestedOnlyOnce() {
        let model = AppModel(AppStart(opensSettings: true))
        #expect(model.takeSettingsRequest())
        #expect(!model.takeSettingsRequest())
        #expect(!AppModel(.standard).takeSettingsRequest())
    }
}
