import KoeAppCore
import SwiftUI

/// The main window, the settings window and the menu commands.
public struct KoeScenes: Scene {
    private let model: AppModel
    private let card: CardModel
    private let network: NetworkSwitchModel
    private let quitter: AppQuitter?

    public init(model: AppModel, card: CardModel, network: NetworkSwitchModel, quitter: AppQuitter? = nil) {
        self.model = model
        self.card = card
        self.network = network
        self.quitter = quitter
    }

    public var body: some Scene {
        Window("koe", id: "main") {
            MainView(model: model, card: card, network: network, quitter: quitter)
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
                Button("未结束的网络切换") {
                    network.show()
                    quitter?.opensWindow?()
                }
                .disabled(network.phase == .idle || network.isPresented)
            }
        }
        Settings {
            SettingsView(card: card)
        }
    }
}
