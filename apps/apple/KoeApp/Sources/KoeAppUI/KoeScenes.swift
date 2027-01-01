import KoeAppCore
import SwiftUI

/// The main window, the settings window and the menu commands.
public struct KoeScenes: Scene {
    static let mainWindow = "main"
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
        Window("koe", id: Self.mainWindow) {
            MainView(model: model, card: card, network: network, quitter: quitter)
        }
        .defaultSize(width: KoeTokens.Size.windowWidth, height: KoeTokens.Size.windowHeight)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("录音库") { LibraryCommands(library: model.library) }
            CommandMenu("录音卡") {
                CardListCommands(list: card.list)
                Divider()
                DownloadCommands(downloads: model.downloads, card: card)
            }
            CommandMenu("播放") { PlaybackCommands(player: model.player) }
            CommandMenu("前往") {
                PageCommands(model: model)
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

/// Also brings the window back: it can be closed while a download goes on.
private struct PageCommands: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("全部录音") { show(model.showLibrary) }.keyboardShortcut("1")
        Button("录音卡") { show(model.connectCard) }.keyboardShortcut("2")
    }

    private func show(_ page: () -> Void) {
        page()
        openWindow(id: KoeScenes.mainWindow)
    }
}
