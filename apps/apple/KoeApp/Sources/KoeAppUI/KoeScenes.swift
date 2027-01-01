import KoeAppCore
import SwiftUI

/// The main window, the settings window and the menu commands.
public struct KoeScenes: Scene {
    private let model: AppModel
    private let card: CardModel

    public init(model: AppModel, card: CardModel) {
        self.model = model
        self.card = card
    }

    public var body: some Scene {
        Window("koe", id: "main") {
            MainView(model: model, card: card)
        }
        .defaultSize(width: KoeTokens.Size.windowWidth, height: KoeTokens.Size.windowHeight)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("录音库") { LibraryCommands(library: model.library) }
            CommandMenu("录音卡") { CardListCommands(list: card.list) }
            CommandMenu("播放") { PlaybackCommands(player: model.player) }
            CommandMenu("前往") {
                Button("全部录音", action: model.showLibrary).keyboardShortcut("1")
                Button("录音卡", action: model.connectCard).keyboardShortcut("2")
            }
        }
        Settings {
            SettingsView(card: card)
        }
    }
}
