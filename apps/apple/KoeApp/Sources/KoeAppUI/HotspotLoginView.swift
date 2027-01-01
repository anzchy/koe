import KoeAppCore
import SwiftUI

/// The hotspot's name and password for the Wi-Fi menu, or the form to enter them. Used where
/// the network is switched, and in the settings.
struct HotspotLoginView: View {
    let login: HotspotLoginModel
    /// Without a stored login the form is shown at once. The settings show a button instead.
    var asksAtOnce = true
    /// False while another window shows the same and has it read.
    var isSpoken = true
    @Environment(\.announce) private var announce

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.sm) {
            switch login.state {
            case .unknown: EmptyView()
            case .missing:
                if asksAtOnce || login.isEditing {
                    HotspotLoginForm(login: login, canCancel: login.isEditing)
                } else {
                    LabeledContent("还没有保存") { editButton("输入…", label: "输入热点名称和密码") }
                }
            case .unreadable:
                Label(HotspotLoginModel.unreadableText, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(KoeTokens.Palette.errorText.color)
                Button("重试", action: login.reload)
            case .ready:
                if login.isEditing { HotspotLoginForm(login: login, canCancel: true) } else { stored }
            }
            if let lock = login.lock, login.state == .ready || login.state == .missing {
                Text(lock.text).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            if let notice = login.notice {
                Group {
                    if notice.isWarning {
                        Label(notice.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(KoeTokens.Palette.errorText.color)
                    } else {
                        Text(notice.text).foregroundStyle(KoeTokens.Palette.textSecondary.color)
                    }
                }
                .font(KoeFont.listSubtitle)
            }
        }
        .font(KoeFont.body)
        .onChange(of: login.announcement) { _, text in if isSpoken { announce(text) } }
        // The window of the switch says it together with its title.
        .onAppear { if isSpoken, !asksAtOnce, login.state == .unreadable { announce(login.announcement) } }
        .onDisappear(perform: login.conceal)
    }

    @ViewBuilder private var stored: some View {
        LabeledContent("热点名称", value: login.name ?? "")
        LabeledContent("热点密码") {
            Text(login.shownPhrase)
                .monospaced()
                .accessibilityLabel(login.isRevealed ? login.shownPhrase : "已隐藏")
        }
        HStack(spacing: KoeTokens.Spacing.sm) {
            Label("已保存", systemImage: "checkmark.circle.fill")
                .font(KoeFont.listSubtitle)
                .foregroundStyle(KoeTokens.Palette.successText.color)
                .accessibilityLabel("热点名称和密码已保存")
            Spacer()
            Button(login.isRevealed ? "隐藏" : "显示", action: login.toggleReveal)
                .accessibilityLabel(login.isRevealed ? "隐藏热点密码" : "显示热点密码")
            Button("拷贝密码", action: login.copyPhrase)
            editButton("重新输入…", label: "重新输入热点名称和密码")
        }
    }

    private func editButton(_ title: String, label: String) -> some View {
        Button(title, action: login.edit)
            .accessibilityLabel(label)
            .accessibilityHint(login.lock?.text ?? "")
            .disabled(login.lock != nil)
    }
}

/// The entries live only in this view, and are cleared once accepted or when it goes away.
private struct HotspotLoginForm: View {
    private enum Field { case name, phrase }

    let login: HotspotLoginModel
    let canCancel: Bool
    @State private var name = ""
    @State private var phrase = ""
    @State private var problem: HotspotLoginProblem?
    @FocusState private var focus: Field?
    @Environment(\.announce) private var announce

    var body: some View {
        Text(login.state == .ready ? "请重新输入这张录音卡热点的名称和密码。存入钥匙串后才会替换原来的。"
                                   : "请输入录音卡热点的名称和密码。只需输入一次，只存入本机钥匙串。")
            .foregroundStyle(KoeTokens.Palette.textSecondary.color)
        TextField("热点名称", text: $name)
            .textFieldStyle(.roundedBorder) // a grouped form draws none of its own
            .focused($focus, equals: .name)
            .onSubmit { focus = .phrase }
            .onAppear {
                name = login.name ?? "" // shown anyway, and often right
                focus = .name
            }
        SecureField("热点密码", text: $phrase).focused($focus, equals: .phrase).onSubmit(save).textFieldStyle(.roundedBorder)
        if let problem {
            Label(problem.text, systemImage: "exclamationmark.triangle.fill")
                .font(KoeFont.listSubtitle)
                .foregroundStyle(KoeTokens.Palette.errorText.color)
        }
        HStack(spacing: KoeTokens.Spacing.sm) {
            Spacer()
            if canCancel {
                Button("不改了", action: login.cancelEditing)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("不修改热点名称和密码")
                    .disabled(login.isSaving)
            }
            Button("存入钥匙串", action: save)
                .buttonStyle(KoePrimaryButtonStyle())
                .disabled(login.isSaving || login.lock != nil)
        }
        .onDisappear {
            name = ""
            phrase = ""
        }
    }

    // Kept until the keychain has accepted them: the form goes away then.
    private func save() {
        problem = login.save(name: name, phrase: phrase)
        announce(problem?.text)
    }
}
