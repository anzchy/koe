import KoeAppCore
import SwiftUI

struct MainView: View {
    let model: AppModel
    let card: CardModel
    let network: NetworkSwitchModel
    let quitter: AppQuitter?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var library = model.library
        NavigationSplitView {
            SidebarView(model: model, card: card)
                .navigationSplitViewColumnWidth(min: KoeTokens.Size.sidebarMin, ideal: KoeTokens.Size.sidebarIdeal, max: KoeTokens.Size.sidebarMax)
        } content: {
            Group {
                switch model.page {
                case .library: RecordingListView(library: model.library)
                case .card: CardColumn(card: card, downloads: model.downloads)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { DownloadStrip(model: model) }
            .navigationSplitViewColumnWidth(min: KoeTokens.Size.listMin, ideal: KoeTokens.Size.listIdeal, max: KoeTokens.Size.listMax)
        } detail: {
            Group {
                switch model.page {
                case .library: LibraryDetailView(model: model)
                case .card: CardView(card: card, downloads: model.downloads, network: network)
                }
            }
            .navigationSplitViewColumnWidth(min: KoeTokens.Size.detailMin, ideal: KoeTokens.Size.detailIdeal)
        }
        .frame(minWidth: KoeTokens.Size.windowMinWidth, minHeight: KoeTokens.Size.windowMinHeight)
        .navigationTitle("koe")
        .navigationSubtitle(model.isDemo ? "演示模式 · 模拟数据" : "")
        .tint(KoeTokens.Palette.accent.color)
        .sheet(item: $library.renaming) { TitleEditor(library: library, recording: $0) }
        .sheet(isPresented: isSwitching) { NetworkSwitchSheet(network: network, downloads: model.downloads) }
        .alert(library.notice ?? "", isPresented: hasNotice) {}
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            library.dayChanged()
        }
        .onChange(of: library.selectedRecording, initial: true) { model.selectionChanged() }
        .background(PlaybackKeyMonitor(player: model.player))
        .task { if model.takeSettingsRequest() { openSettings() } }
        .onChange(of: DownloadText().announcement(model.downloads.phase)) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
        .task { await model.load() }
        .task { network.load() }
        .onAppear { quitter?.opensWindow = { openWindow(id: KoeScenes.mainWindow) } } // kept after the window closes
    }

    // The model alone decides when the sheet goes away. One sheet at a time: it waits
    // while a title is being edited, so that no typing is lost.
    private var isSwitching: Binding<Bool> { Binding { network.isPresented && model.library.renaming == nil } set: { _ in } }

    private var hasNotice: Binding<Bool> {
        Binding { model.library.notice != nil } set: { if !$0 { model.library.notice = nil } }
    }
}

/// A short line in the middle of a column that has nothing to list.
struct ColumnNote: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(KoeFont.body)
            .foregroundStyle(KoeTokens.Palette.textSecondary.color)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
