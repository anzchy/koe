import AppKit
import Foundation
import Testing
@testable import KoeAppCore
@testable import KoeAppUI

/// The player inside the app: real library paths, demo pages and the space key.
@MainActor @Suite struct PlaybackAppTests {
    private func demo(_ page: String) async throws -> AppModel {
        let folder = try TestFolder(), model = AppModel(arguments: ["koe", "--demo=" + page], place: folder.place)
        #expect(model.isDemo)
        await model.library.load()
        model.selectionChanged()
        await model.player.settle()
        #expect(try folder.contents().isEmpty)
        return model
    }

    // #115: the page has a button for the Finder right below the player.
    @Test func damagedFileIsNotOfferedInTheFinderTwice() {
        #expect(PlaybackProblem.undecodable.action == nil && PlaybackProblem.undecodable.message.contains("访达"))
        for problem in PlaybackProblem.allCases where problem != .undecodable { #expect(problem.action != nil) }
    }

    @Test func demoPagesShowEachPlaybackState() async throws {
        let playing = try await demo("playing").player
        #expect(playing.phase == .playing && playing.position > 0)
        let paused = try await demo("paused").player
        #expect(paused.phase == .paused && paused.position > 0)
        #expect(try await demo("undecodable").player.phase == .failed(.undecodable))
        let missing = try await demo("file-missing")
        #expect(missing.library.selectedRecording?.file == .missing && missing.player.phase == .empty)
        #expect(try await demo("library").player.phase == .empty) // nothing is chosen for the user
    }

    @Test func aRegisteredRecordingIsFoundThroughTheLibrary() async throws {
        let folder = try TestFolder(), access = LibraryAccess(place: folder.place)
        let (id, file) = try await SyntheticRecording.register(in: access.library())
        let engine = FakeEngine(), model = AppModel(.standard, library: access, engine: engine)
        await model.library.load()
        model.library.selection = id
        model.selectionChanged()
        await model.player.settle()
        #expect(model.player.phase == .paused)
        #expect(await engine.calls == [.open(file.lastPathComponent)])

        // Gone after the list was read: named as missing, and nothing is made in its place.
        model.library.selection = nil
        model.selectionChanged()
        try FileManager.default.removeItem(at: file)
        model.library.selection = id
        model.selectionChanged()
        await model.player.settle()
        #expect(model.player.phase == .failed(.missing) && !folder.exists(file))
        await model.close()
        #expect(model.player.phase == .empty)
    }

    @Test func spaceIsLeftToWhateverUsesItself() {
        #expect(PlaybackKey.usesSpace(NSTextView()))
        #expect(PlaybackKey.usesSpace(NSTextField()))
        #expect(PlaybackKey.usesSpace(NSButton()))
        #expect(!PlaybackKey.usesSpace(NSTableView()))
        #expect(!PlaybackKey.usesSpace(NSSlider()))
        #expect(!PlaybackKey.usesSpace(nil))
        #expect(PlaybackKey.usesSpace(role: .textField) && PlaybackKey.usesSpace(role: .button))
        #expect(!PlaybackKey.usesSpace(role: .slider) && !PlaybackKey.usesSpace(role: nil))
    }

    private func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 49))
    }

    @Test func onlyAPlainSpaceCounts() throws {
        #expect(PlaybackKey.isPlainSpace(try key(" ")))
        #expect(PlaybackKey.isPlainSpace(try key(" ", .capsLock)))
        #expect(!PlaybackKey.isPlainSpace(try key("a")))
        for modifier in [NSEvent.ModifierFlags.command, .option, .control, .shift] {
            #expect(!PlaybackKey.isPlainSpace(try key(" ", modifier)))
        }
    }
}
