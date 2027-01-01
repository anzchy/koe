import KoeAppCore
import SwiftUI

/// The hotspot's name and password for the Wi-Fi menu, or the form to enter them once.
struct HotspotLoginView: View {
    let login: HotspotLoginModel

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.sm) {
            switch login.state {
            case .unknown: EmptyView()
            case .missing: HotspotLoginForm(login: login)
            case .unreadable:
                Text("读不到本机钥匙串。请确认登录钥匙串已解锁，并允许 koe 读取。").foregroundStyle(KoeTokens.Palette.errorText.color)
                Button("重试", action: login.reload)
            case .ready: stored
            }
            if let notice = login.notice {
                Text(notice.text)
                    .font(KoeFont.listSubtitle)
                    .foregroundStyle(notice == .notSaved ? KoeTokens.Palette.errorText.color : KoeTokens.Palette.textSecondary.color)
            }
        }
        .font(KoeFont.body)
        .onChange(of: login.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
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
            Spacer()
            Button(login.isRevealed ? "隐藏" : "显示", action: login.toggleReveal)
                .accessibilityLabel(login.isRevealed ? "隐藏热点密码" : "显示热点密码")
            Button("拷贝密码", action: login.copyPhrase)
        }
    }
}

/// The entries live only in this view, and are cleared once accepted or when it goes away.
private struct HotspotLoginForm: View {
    let login: HotspotLoginModel
    @State private var name = ""
    @State private var phrase = ""
    @State private var problem: HotspotLoginProblem?
    @FocusState private var isNameFocused: Bool

    var body: some View {
        Text("请输入录音卡热点的名称和密码。只需输入一次，只存入本机钥匙串。").foregroundStyle(.secondary)
        TextField("热点名称", text: $name)
            .focused($isNameFocused)
            .onAppear { isNameFocused = true }
        SecureField("热点密码", text: $phrase).onSubmit(save)
        if let problem {
            Label(problem.text, systemImage: "exclamationmark.triangle.fill")
                .font(KoeFont.listSubtitle)
                .foregroundStyle(KoeTokens.Palette.errorText.color)
        }
        HStack {
            Spacer()
            Button("存入钥匙串", action: save).buttonStyle(KoePrimaryButtonStyle())
        }
        .onDisappear {
            name = ""
            phrase = ""
        }
    }

    // Kept until the keychain has accepted them: the form goes away then.
    private func save() {
        problem = login.save(name: name, phrase: phrase)
        if let problem { AccessibilityNotification.Announcement(problem.text).post() }
    }
}
