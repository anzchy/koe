import KoeAppCore
import SwiftUI

struct SidebarView: View {
    let model: AppModel
    let card: CardModel

    var body: some View {
        List(selection: page) {
            Section("录音库") {
                Label("全部录音", systemImage: "waveform")
                    .badge(Text(model.recordings.count, format: .number))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("全部录音，\(model.recordings.count) 条")
                    .tag(AppPage.library)
            }
            Section("录音卡") {
                Label(card.connectedCard?.name ?? card.phase.status, systemImage: "sensor.tag.radiowaves.forward")
                    .badge(card.connectedCard == nil ? nil : Text(card.phase.status))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("录音卡，" + (card.connectedCard.map { $0.name + "，" } ?? "") + card.phase.status)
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
