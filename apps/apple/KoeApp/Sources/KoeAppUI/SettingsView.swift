import KoeAppCore
import SwiftUI

struct SettingsView: View {
    let card: CardModel
    let network: NetworkSwitchModel

    var body: some View {
        TabView {
            Tab("通用", systemImage: "gearshape") {
                Form {
                    Section("快捷键") {
                        LabeledContent("全部录音", value: "⌘1")
                        LabeledContent("录音卡", value: "⌘2")
                        LabeledContent("设置", value: "⌘,")
                    }
                }
            }
            Tab("录音卡", systemImage: "sensor.tag.radiowaves.forward") {
                CardSettingsView(card: card, network: network)
            }
            Tab("关于", systemImage: "info.circle") {
                Form {
                    LabeledContent("koe", value: info("CFBundleShortVersionString"))
                    LabeledContent("应用标识", value: info("CFBundleIdentifier"))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: KoeTokens.Size.settingsWidth, height: KoeTokens.Size.settingsHeight)
        .tint(KoeTokens.Palette.accent.color)
        .modifier(CardAnnouncements(card: card, isMainWindow: false))
    }

    private func info(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "未知"
    }
}
