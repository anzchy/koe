import KoeAppCore
import SwiftUI

/// The sheet over the main window, for a transfer over Wi-Fi or for a switch that an earlier
/// run did not finish.
struct NetworkSwitchSheet: View {
    let network: NetworkSwitchModel
    let downloads: DownloadModel

    var body: some View {
        NetworkSwitchView(network: network, downloads: downloads)
            .frame(width: KoeTokens.Size.detailMin, height: KoeTokens.Size.detailMin) // fits the smallest window
            .interactiveDismissDisabled()
    }
}

/// Shows the state of a switch and the actions it allows. Every rule is in the model.
struct NetworkSwitchView: View {
    let network: NetworkSwitchModel
    let downloads: DownloadModel
    private let text = DownloadText()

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
                Text.wrapping(network.phase.title).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
            }
            if !network.phase.note.isEmpty {
                Text.wrapping(network.phase.note).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
        }
    }

    private var isBusy: Bool {
        switch network.phase {
        case .looking, .preparing, .joining, .connected, .confirmed, .closing, .restoring: true
        case .idle, .enteringLogin, .confirming, .refused, .finished: false
        }
    }

    @ViewBuilder private var content: some View {
        switch network.phase {
        case .enteringLogin: HotspotLoginView(login: network.login)
        case .confirming(let notes):
            ForEach(notes, id: \.self) { NetworkNote(text: $0.text, isWarning: true) }
            HotspotLoginView(login: network.login)
        case .joining(let status):
            NetworkNote(text: status.text, isWarning: status.isWarning)
            states
            HotspotLoginView(login: network.login)
        case .finished(let report):
            if let note = report.ending.note { NetworkNote(text: note, isWarning: true) }
            // The strip with the same words is behind this sheet.
            if report.ending == .lastTime, let note = earlierDownload { NetworkNote(text: note, isWarning: true) }
            if network.mayLoginBeWrong {
                NetworkNote(text: "如果加入时提示密码不对，或者找不到这个热点，可能是存错了。可以在这里重新输入。", isWarning: false)
                HotspotLoginView(login: network.login)
            }
            SwitchReportView(report: report, recordings: recordings)
            if network.markerRemains {
                NetworkNote(text: "没能清除这次切换的记录，下次启动时还会提示。可以再点一次“\(Self.finishTitle(report))”。", isWarning: true)
            }
        case .preparing, .connected, .confirmed, .closing, .restoring: states
        case .idle, .looking, .refused: EmptyView()
        }
    }

    private var earlierDownload: String? {
        text.interrupted(downloads.interrupted, recovered: downloads.recovered, failed: downloads.recoveryFailed)
    }

    /// `nil` when there is no batch, as after a restart.
    private var recordings: String? {
        guard !downloads.items.isEmpty else { return nil }
        return text.savedOf(downloads.savedCount, total: downloads.items.count)
    }

    /// The recordings, this Mac's network and the card's hotspot. None stands for another.
    private var states: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.md) {
            if let recordings { state("录音", recordings) }
            if network.phase == .confirmed || network.phase == .connected, let item = downloads.currentItem {
                state("正在下载", item.title)
                if downloads.phase == .running(.receiving) { DownloadProgressView(progress: downloads.progress, alignment: .leading) }
            }
            if let text = network.networkText { state("Mac 网络", text) }
            if let text = network.hotspotText { state("卡热点", text) }
        }
    }

    private func state(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: KoeTokens.Spacing.sm) {
            Text(name).font(KoeFont.listTitle)
            Text.wrapping(value).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + "：" + value)
    }

    @ViewBuilder private var buttons: some View {
        switch network.phase {
        case .idle, .closing: EmptyView()
        case .enteringLogin:
            cancel("取消")
            if network.login.isUsable { primary("继续", action: network.useLogin) }
        case .looking, .preparing: cancel("取消")
        case .confirming:
            cancel("取消")
            if network.login.isUsable { primary("打开热点并切换", action: network.start) }
        case .refused: primary("好", action: network.cancel)
        case .joining(let status):
            cancel("取消")
            primary("我已加入", action: network.checkNow).disabled(status == .checking)
        case .connected, .confirmed: cancel("停止传输")
        case .restoring: cancel("不再等待")
        // The form has its own buttons, and the Return key belongs to it.
        case .finished where network.login.isEditing && network.mayLoginBeWrong: EmptyView()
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
        // While the login is entered again, the Escape key only ends that.
        Button(title, action: network.cancel).keyboardShortcut(network.login.isEditing ? nil : .cancelAction)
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
        Label { Text.wrapping(text) } icon: { Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle") }
            .font(KoeFont.body)
            .foregroundStyle(isWarning ? KoeTokens.Palette.warningText.color : KoeTokens.Palette.textSecondary.color)
    }
}

/// The results one below the other, each with its own answer.
private struct SwitchReportView: View {
    let report: SwitchReport
    let recordings: String?

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.md) {
            if let recordings {
                HStack(alignment: .firstTextBaseline, spacing: KoeTokens.Spacing.sm) {
                    Image(systemName: "waveform").foregroundStyle(KoeTokens.Palette.textSecondary.color)
                    Text("录音").font(KoeFont.listTitle)
                    Text(recordings).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("录音：" + recordings)
            }
            row("卡热点", report.hotspot?.text ?? "不知道是否已关闭", isGood: report.hotspot == .closed || report.hotspot == .notOpened)
            row("离开卡热点", report.left.leftText, isGood: report.left == .yes)
            row("原来的网络", report.original.text, isGood: report.original == .confirmed || report.original == .likely)
            row("互联网", report.internet.text, isGood: report.internet == .reported)
        }
        if report.needsAttention {
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.tight) {
                Text("接下来").font(KoeFont.listTitle).accessibilityAddTraits(.isHeader)
                ForEach(Array(report.manualSteps.enumerated()), id: \.offset) { index, step in
                    Text.wrapping("\(index + 1). \(step)").font(KoeFont.body)
                }
            }
        }
        if let advice = report.forgetAdvice {
            Text.wrapping(advice).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        }
    }

    private func row(_ name: String, _ answer: String, isGood: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: KoeTokens.Spacing.sm) {
            Image(systemName: isGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isGood ? KoeTokens.Palette.successGraphic.color : KoeTokens.Palette.warningGraphic.color)
            Text(name).font(KoeFont.listTitle)
            Text.wrapping(answer).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + "：" + answer)
    }
}
