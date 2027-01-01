import KoeAppCore
import SwiftUI

struct SidebarView: View {
    let model: AppModel
    let card: CardModel

    var body: some View {
        List(selection: page) {
            Section("录音库") {
                // No number while it is unknown: a zero would mean an empty library.
                Label("全部录音", systemImage: "waveform")
                    .badge(model.library.count.map { Text($0, format: .number) })
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("全部录音" + (model.library.count.map { "，\($0) 条" } ?? ""))
                    .tag(AppPage.library)
            }
            Section("录音卡") {
                let status = DownloadText().badge(model.downloads.phase) ?? card.phase.status
                Label(card.connectedCard?.name ?? status, systemImage: "sensor.tag.radiowaves.forward")
                    .badge(card.connectedCard == nil ? nil : Text(status))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("录音卡，" + (card.connectedCard.map { $0.name + "，" } ?? "") + status)
                    .tag(AppPage.card)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("导航侧栏")
    }

    // A list selection can be cleared; the window always shows one page.
    private var page: Binding<AppPage?> {
        Binding { model.page } set: { if let page = $0 { model.page = page } }
    }
}
