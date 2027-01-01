import KoeAppCore
import SwiftUI

struct MainView: View {
    let model: AppModel
    let card: CardModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model, card: card)
                .navigationSplitViewColumnWidth(min: KoeTokens.Size.sidebarMin, ideal: KoeTokens.Size.sidebarIdeal, max: KoeTokens.Size.sidebarMax)
        } content: {
            Group {
                switch model.page {
                case .library: RecordingListView(model: model)
                case .card: NearbyCardList(card: card)
                }
            }
            .navigationSplitViewColumnWidth(min: KoeTokens.Size.listMin, ideal: KoeTokens.Size.listIdeal, max: KoeTokens.Size.listMax)
        } detail: {
            Group {
                switch model.page {
                case .library: LibraryDetailView(model: model)
                case .card: CardView(card: card)
                }
            }
            .navigationSplitViewColumnWidth(min: KoeTokens.Size.detailMin, ideal: KoeTokens.Size.detailIdeal)
        }
        .frame(minWidth: KoeTokens.Size.windowMinWidth, minHeight: KoeTokens.Size.windowMinHeight)
        .navigationTitle("koe")
        .navigationSubtitle(model.isDemo ? "演示模式 · 模拟数据" : "")
        .tint(KoeTokens.Palette.accent.color)
        .task { if model.takeSettingsRequest() { openSettings() } }
    }
}

/// A short line in the middle of a column that has nothing to list.
struct ColumnNote: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(KoeFont.body)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
