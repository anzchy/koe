import KoeAppCore
import SwiftUI

/// Replacing what is stored: the key of each card, and the transport configuration.
struct CardSettingsView: View {
    private enum Editing: Equatable { case transport, key(SavedCard.ID) }

    let card: CardModel
    @State private var editing: Editing?

    init(card: CardModel) { self.card = card }

    var body: some View {
        Form {
            Section("已保存的录音卡") {
                if card.savedCards.isEmpty {
                    Text("还没有。第一次连接成功后，密钥会保存在本机钥匙串。").foregroundStyle(.secondary)
                }
                ForEach(card.savedCards) { saved in
                    LabeledContent(saved.name) {
                        Button("更换密钥…") { editing = .key(saved.id) }
                            .accessibilityLabel("更换 \(saved.name) 的密钥")
                            .disabled(card.isBusy || card.isDownloading || card.transport != .ready)
                    }
                    if editing == .key(saved.id) {
                        hint("请让录音卡在附近并亮起白灯。koe 会先断开当前连接，再用新密钥验证；通过后才替换原来的密钥。")
                        SecretForm(label: "新的录音卡密钥", button: "验证并替换", isDemo: card.isDemo, isBusy: card.isBusy || card.isDownloading, cancel: stopEditing) { text in
                            accepted(card.replaceKey(of: saved, with: text))
                        }
                    }
                }
            }
            Section("传输层配置") {
                LabeledContent(transportStatus) {
                    Button(card.transport == .ready ? "更换…" : "导入…") { editing = .transport }
                        .accessibilityLabel(card.transport == .ready ? "更换传输层配置" : "导入传输层配置")
                        .disabled(card.isBusy || card.isDownloading || card.transport == .unknown)
                }
                if editing == .transport {
                    hint("连接录音卡需要的 32 位十六进制配置，只存入本机钥匙串。导入时只检查格式，下次连接时才会用到。")
                    SecretForm(label: "传输层配置", button: "导入", isDemo: card.isDemo, isBusy: card.isBusy || card.isDownloading, cancel: stopEditing) { text in
                        accepted(card.importTransport(text))
                    }
                }
            }
            Section("连接状态") {
                LabeledContent("录音卡", value: (card.connectedCard.map { $0.name + " · " } ?? "") + card.phase.status)
                if case .problem(let problem) = card.phase {
                    Text(problem.note).foregroundStyle(.secondary)
                    // A key is entered again with the forms above, one of which may be open.
                    if editing == nil, problem.action != .editKey {
                        HStack { CardProblemButtons(card: card, problem: problem) }
                    }
                }
                CardNoticeView(card: card)
                if card.isBusy { Button("取消", action: card.cancel) }
                if card.isDownloading {
                    hint("正在下载。下载结束后才能更换密钥或断开录音卡。")
                } else if card.connectedCard != nil {
                    Button("断开录音卡", action: card.disconnect)
                }
            }
        }
        .onAppear(perform: card.load)
    }

    private var transportStatus: String {
        switch card.transport {
        case .unknown: "还没有读取"
        case .missing: "还没有导入"
        case .ready: "已导入"
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(KoeFont.listSubtitle).foregroundStyle(.secondary)
    }

    private func stopEditing() { editing = nil }

    private func accepted(_ isAccepted: Bool) -> Bool {
        if isAccepted { editing = nil }
        return isAccepted
    }
}
