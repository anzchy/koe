import KoeAppCore
import SwiftUI

/// The sheet over the main window. In the released App it only appears for a switch that an
/// earlier run did not finish, until the transfer page offers a new one.
struct NetworkSwitchSheet: View {
    let network: NetworkSwitchModel

    var body: some View {
        NetworkSwitchView(network: network)
            .frame(width: KoeTokens.Size.detailMin, height: KoeTokens.Size.detailMin) // fits the smallest window
            .interactiveDismissDisabled()
    }
}

/// Shows the state of a switch and the actions it allows. Every rule is in the model.
struct NetworkSwitchView: View {
    let network: NetworkSwitchModel

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.lg) {
            ScrollView {
                VStack(alignment: .leading, spacing: KoeTokens.Spacing.lg) {
                    header
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack(spacing: KoeTokens.Spacing.sm) {
                Spacer()
                buttons
            }
        }
        .padding(KoeTokens.Spacing.xl)
        .onChange(of: network.phase, initial: true) { old, new in announce(from: old, to: new) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.tight) {
            HStack(spacing: KoeTokens.Spacing.sm) {
                if isBusy { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(network.phase.title).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
            }
            if !network.phase.note.isEmpty {
                Text(network.phase.note).font(KoeFont.body).foregroundStyle(.secondary)
            }
        }
    }

    private var isBusy: Bool {
        switch network.phase {
        case .looking, .preparing, .joining, .connected, .closing, .restoring: true
        case .idle, .confirming, .refused, .finished: false
        }
    }

    @ViewBuilder private var content: some View {
        switch network.phase {
        case .confirming(let notes):
            ForEach(notes, id: \.self) { NetworkNote(text: $0.text, isWarning: true) }
            HotspotLoginView(login: network.login)
        case .joining(let status):
            NetworkNote(text: status.text, isWarning: status.isWarning)
            HotspotLoginView(login: network.login)
        case .finished(let report):
            SwitchReportView(report: report)
            if network.markerRemains {
                NetworkNote(text: "没能清除这次切换的记录，下次启动时还会提示。可以再点一次“\(Self.finishTitle(report))”。", isWarning: true)
            }
        case .idle, .looking, .refused, .preparing, .connected, .closing, .restoring:
            EmptyView()
        }
    }

    @ViewBuilder private var buttons: some View {
        switch network.phase {
        case .idle, .closing: EmptyView()
        case .looking, .preparing: cancel("取消")
        case .confirming:
            cancel("取消")
            if network.login.state == .ready { primary("打开热点并切换", action: network.start) }
        case .refused: primary("好", action: network.cancel)
        case .joining(let status):
            cancel("取消")
            primary("我已加入", action: network.checkNow).disabled(status == .checking)
        case .connected: cancel("停止传输")
        case .restoring: cancel("不再等待")
        case .finished(let report):
            if report.needsAttention {
                Button("稍后处理", action: network.later).keyboardShortcut(.cancelAction)
                Button(Self.finishTitle(report), action: network.finish)
                primary("重新检查", action: network.recheck)
            } else {
                Button("重新检查", action: network.recheck)
                primary(Self.finishTitle(report), action: network.finish)
            }
        }
    }

    private static func finishTitle(_ report: SwitchReport) -> String { report.needsAttention ? "已处理好，结束" : "完成" }

    private func cancel(_ title: String) -> some View {
        Button(title, action: network.cancel).keyboardShortcut(.cancelAction)
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(KoePrimaryButtonStyle()).keyboardShortcut(.defaultAction)
    }

    /// Each step once. While waiting, only what the user has to act on.
    private func announce(from old: SwitchPhase, to new: SwitchPhase) {
        var words = new.title
        switch new {
        case .idle: return
        case .joining(let status):
            if case .joining = old, old != new {
                guard status.isWarning else { return }
                words = status.text
            }
        case .finished(let report): words += "。" + report.original.text
        default: break
        }
        AccessibilityNotification.Announcement(words).post()
    }
}

private struct NetworkNote: View {
    let text: String
    let isWarning: Bool

    var body: some View {
        Label(text, systemImage: isWarning ? "exclamationmark.triangle.fill" : "info.circle")
            .font(KoeFont.body)
            .foregroundStyle(isWarning ? KoeTokens.Palette.warningText.color : KoeTokens.Palette.textSecondary.color)
    }
}

/// The results one below the other, each with its own answer.
private struct SwitchReportView: View {
    let report: SwitchReport

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.md) {
            row("卡热点", report.hotspot?.text ?? "不知道是否已关闭", isGood: report.hotspot == .closed || report.hotspot == .notOpened)
            row("离开卡热点", report.left.leftText, isGood: report.left == .yes)
            row("原来的网络", report.original.text, isGood: report.original == .confirmed || report.original == .likely)
            row("互联网", report.internet.text, isGood: report.internet == .reported)
        }
        if report.needsAttention {
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.tight) {
                Text("接下来").font(KoeFont.listTitle).accessibilityAddTraits(.isHeader)
                ForEach(Array(report.manualSteps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)").font(KoeFont.body)
                }
            }
        }
        if let advice = report.forgetAdvice {
            Text(advice).font(KoeFont.listSubtitle).foregroundStyle(.secondary)
        }
    }

    private func row(_ name: String, _ answer: String, isGood: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: KoeTokens.Spacing.sm) {
            Image(systemName: isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isGood ? KoeTokens.Palette.successGraphic.color : KoeTokens.Palette.warningGraphic.color)
            Text(name).font(KoeFont.listTitle)
            Text(answer).font(KoeFont.body).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + "：" + answer)
    }
}
