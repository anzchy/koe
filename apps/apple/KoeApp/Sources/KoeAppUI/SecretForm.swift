import KoeAppCore
import SwiftUI

/// One masked entry of 32 hexadecimal digits. The text lives only in this view and
/// is cleared as soon as it was accepted or the view goes away.
struct SecretForm: View {
    let label: String
    let button: String
    let isDemo: Bool
    let isBusy: Bool
    let cancel: (@MainActor () -> Void)?
    let submit: @MainActor (String) -> Bool
    @State private var text = ""
    @State private var hint: String?
    @FocusState private var isFocused: Bool
    @Environment(\.announce) private var announce

    /// `submit` returns false if the format was refused. Nothing can be submitted while `isBusy`.
    init(label: String, button: String, isDemo: Bool, isBusy: Bool = false, cancel: (@MainActor () -> Void)? = nil,
         submit: @escaping @MainActor (String) -> Bool) {
        self.label = label
        self.button = button
        self.isDemo = isDemo
        self.isBusy = isBusy
        self.cancel = cancel
        self.submit = submit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.sm) {
            SecureField(label, text: $text, prompt: Text("32 位十六进制字符"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .accessibilityLabel(label)
                .onSubmit(send)
                .onChange(of: text) { hint = nil }
            if let hint {
                Label(hint, systemImage: "exclamationmark.triangle.fill")
                    .font(KoeFont.listSubtitle)
                    .foregroundStyle(KoeTokens.Palette.errorText.color)
            }
            #if DEBUG
            if isDemo {
                Text("演示模式：填 32 个 0 即可通过，不会保存。").font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            #endif
            HStack(spacing: KoeTokens.Spacing.sm) {
                Spacer()
                if let cancel { Button("取消", action: cancel).keyboardShortcut(.cancelAction) }
                Button(button, action: send).buttonStyle(KoePrimaryButtonStyle()).disabled(isBusy)
            }
        }
        .multilineTextAlignment(.leading) // the page around it is centred
        .onAppear { isFocused = true }
        .onDisappear { text = "" }
    }

    private func send() {
        guard !isBusy else { return } // also reached with the Return key
        if let problem = CardText.formatHint(text) {
            hint = problem
            announce(problem)
        } else if submit(text) {
            text = ""
        }
    }
}

/// The result of the last action, with the one thing that can still be done about it.
struct CardNoticeView: View {
    let card: CardModel

    var body: some View {
        if card.notice != nil || card.canRetrySave {
            VStack(spacing: KoeTokens.Spacing.sm) {
                if let notice = card.notice {
                    Label(notice.text, systemImage: notice.isWarning ? "exclamationmark.triangle.fill" : "info.circle")
                        .font(KoeFont.listSubtitle)
                        .foregroundStyle(notice.isWarning ? KoeTokens.Palette.warningText.color : KoeTokens.Palette.textSecondary.color)
                }
                // Named in full, because the notice above may be about something else.
                if card.canRetrySave { Button("重试保存密钥", action: card.retrySave) }
            }
        }
    }
}
