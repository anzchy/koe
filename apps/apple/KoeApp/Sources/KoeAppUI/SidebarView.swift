import KoeAppCore
import SwiftUI

struct SidebarView: View {
    let model: AppModel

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
                Label("未连接", systemImage: "sensor.tag.radiowaves.forward")
                    .accessibilityLabel("录音卡，未连接")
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
