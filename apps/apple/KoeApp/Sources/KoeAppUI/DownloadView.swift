import AppKit
import KoeAppCore
import SwiftUI

/// The detail column while there is a download: what happens now, and what can be done.
struct DownloadPanel: View {
    let downloads: DownloadModel
    let network: NetworkSwitchModel
    private let text = DownloadText()

    var body: some View {
        ScrollView {
            VStack(spacing: KoeTokens.Spacing.lg) {
                DownloadSymbol(phase: downloads.phase)
                VStack(spacing: KoeTokens.Spacing.tight) {
                    Text.wrapping(text.title(downloads.phase)).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                    note.font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
                }
                if let count = downloads.shownCount {
                    VStack(spacing: KoeTokens.Spacing.tight) {
                        if let title = downloads.shownTitle { Text(title).font(KoeFont.listTitle) }
                        if downloads.phase == .running(.receiving) { DownloadProgressView(progress: downloads.progress) }
                        Text(count).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
                    }
                }
                DownloadButtons(downloads: downloads)
                NetworkResultLink(network: network)
            }
            .frame(maxWidth: KoeTokens.Size.guideWidth)
            .multilineTextAlignment(.center)
            .padding(KoeTokens.Spacing.xl)
            .frame(maxWidth: .infinity)
        }
        .alert("改用蓝牙下载？", isPresented: isAskingForBluetooth) {
            Button("用蓝牙下载", action: downloads.confirmBluetooth)
            Button("取消", role: .cancel, action: downloads.declineBluetooth).keyboardShortcut(.defaultAction)
        } message: {
            Text(text.bluetoothQuestion(downloads.remainingItems.map(\.title)))
        }
        .background(QuestionKeys(isAsking: isAskingForBluetooth.wrappedValue, decline: downloads.declineBluetooth))
    }

    /// Nobody tells when the card can no longer be reached, so this one note asks each second.
    @ViewBuilder private var note: some View {
        if downloads.phase == .paused(.hotspotNotClosed) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in noteText }
        } else {
            noteText
        }
    }

    private var noteText: Text {
        Text.wrapping(text.note(downloads.phase, saved: downloads.savedCount, unregistered: downloads.unregisteredCount,
                                total: downloads.items.count, mayHotspotBeOpen: downloads.mayHotspotBeOpen,
                                canCloseHotspot: downloads.canCloseHotspot))
    }

    // Each button tells the model, which alone decides. Never over the sheet of the switch.
    private var isAskingForBluetooth: Binding<Bool> {
        Binding { downloads.isConfirmingBluetooth && !network.isPresented } set: { _ in }
    }
}

/// Back to the result of a switch that was put aside. Until it is settled there is no new one.
struct NetworkResultLink: View {
    let network: NetworkSwitchModel

    var body: some View {
        if network.phase != .idle, !network.isPresented {
            Button("先处理上次的网络切换", action: network.show)
        }
    }
}

private struct DownloadSymbol: View {
    let phase: DownloadPhase

    var body: some View {
        Group {
            switch phase {
            case .running, .stopping: ProgressView()
            case .paused, .finished(.failed):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(KoeTokens.Palette.warningGraphic.color)
            case .finished(.completed):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(KoeTokens.Palette.successGraphic.color)
            case .idle, .finished(.partial), .finished(.cancelled):
                Image(systemName: "sensor.tag.radiowaves.forward").foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
        }
        .font(KoeFont.symbol)
        .accessibilityHidden(true)
    }
}

/// The only view that reads the bytes, so a new number redraws nothing else.
struct DownloadProgressView: View {
    let progress: DownloadProgress
    var alignment = HorizontalAlignment.center
    private let text = DownloadText()

    var body: some View {
        let bytes = text.bytes(received: progress.received, target: progress.target), left = text.timeLeft(progress.remaining)
        VStack(alignment: alignment, spacing: KoeTokens.Spacing.xs) {
            ProgressView(value: Double(progress.received), total: Double(max(progress.target, progress.received, 1)))
                .tint(KoeTokens.Palette.progressGraphic.color)
            Text(bytes + " · " + left).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("下载进度")
        .accessibilityValue(bytes + "，" + left)
    }
}

private struct DownloadButtons: View {
    let downloads: DownloadModel

    var body: some View {
        VStack(spacing: KoeTokens.Spacing.sm) {
            switch downloads.phase {
            case .running: running
            case .paused:
                let actions = downloads.actions
                ForEach(actions, id: \.self) { action in
                    if action == actions.first {
                        Button(action.button) { perform(action) }
                            .buttonStyle(KoePrimaryButtonStyle())
                            .keyboardShortcut(.defaultAction)
                            .disabled(!downloads.canPerform(action))
                    } else {
                        Button(action.button) { perform(action) }.disabled(!downloads.canPerform(action))
                    }
                }
            case .finished:
                Button(DownloadText().dismissButton(downloads.phase), action: downloads.dismiss)
                    .buttonStyle(KoePrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            case .idle, .stopping: EmptyView()
            }
        }
    }

    @ViewBuilder private var running: some View {
        if downloads.isCancellingCurrent {
            Text("正在取消这条录音…").font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        } else if downloads.canCancelCurrent, downloads.remainingCount > 1 {
            Button("取消这条", action: downloads.cancelCurrent)
        }
        // No Escape key: it is pressed to leave all kinds of things. The menu has ⌘.
        Button("取消全部下载", action: downloads.cancelAll)
    }

    private func perform(_ action: DownloadAction) {
        if action == .showFolder {
            if let folder = downloads.folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
        } else {
            downloads.perform(action)
        }
    }
}

/// The middle column of the card page: every recording of the batch, with its result on
/// this Mac and the state of its original on the card.
struct DownloadList: View {
    let downloads: DownloadModel

    var body: some View {
        List(downloads.items) { DownloadRow(item: $0) }
            .accessibilityLabel("本次下载的录音")
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    private let text = DownloadText()

    var body: some View {
        HStack(spacing: KoeTokens.Spacing.md) {
            WaveformBadge()
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.xxs) {
                Text(item.title).font(KoeFont.listTitle).lineLimit(1)
                Text(text.subtitle(item)).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            Spacer(minLength: 0)
            if let symbol { Image(systemName: symbol.name).foregroundStyle(symbol.color.color) }
        }
        .frame(minHeight: KoeTokens.Size.rowMinHeight)
        .help(text.subtitle(item))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.spoken(item))
    }

    // The same facts are in the second line, so nothing depends on the color.
    private var symbol: (name: String, color: KoeColorValue)? {
        let warning = (name: "exclamationmark.triangle.fill", color: KoeTokens.Palette.warningGraphic)
        if [.absent, .anomalous, .unknown].contains(item.original) { return warning }
        switch item.result {
        case .saved, .alreadySaved: return (name: "checkmark.circle.fill", color: KoeTokens.Palette.successGraphic)
        case .failed, .savedNotRegistered, .unpublished: return warning
        case .active: return (name: "arrow.down.circle.fill", color: KoeTokens.Palette.progressGraphic)
        case .waiting, .cancelled, .skipped: return nil
        }
    }
}

/// Below the list of either page: the same download for the library page, and what an
/// earlier run of the app left behind.
struct DownloadStrip: View {
    let model: AppModel
    private let text = DownloadText()

    var body: some View {
        let downloads = model.downloads
        if downloads.phase != .idle {
            if model.page == .library { bar { current(downloads) } }
        } else if let note = downloads.earlierText {
            bar { earlier(downloads, note) }
        }
    }

    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.tight) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, KoeTokens.Spacing.md)
            .padding(.vertical, KoeTokens.Spacing.sm)
            .background(.bar)
    }

    @ViewBuilder private func current(_ downloads: DownloadModel) -> some View {
        HStack(spacing: KoeTokens.Spacing.tight) {
            if downloads.phase.isProblem {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(KoeTokens.Palette.warningGraphic.color)
                    .accessibilityHidden(true)
            }
            Text(text.title(downloads.phase))
        }
        .font(KoeFont.listTitle)
        if let count = downloads.shownCount {
            Text([downloads.shownTitle, count].compactMap { $0 }.joined(separator: " · "))
                .font(KoeFont.listSubtitle)
                .foregroundStyle(KoeTokens.Palette.textSecondary.color)
                .lineLimit(1)
        }
        if downloads.phase == .running(.receiving) { DownloadProgressView(progress: downloads.progress, alignment: .leading) }
        HStack(spacing: KoeTokens.Spacing.sm) {
            Button("查看下载", action: model.connectCard)
            if case .finished = downloads.phase { Button("完成", action: downloads.dismiss) }
        }
    }

    @ViewBuilder private func earlier(_ downloads: DownloadModel, _ note: String) -> some View {
        // No fixed size: it would also hold for the narrowest column, and make the window's content too tall.
        Text(note).font(KoeFont.listSubtitle)
        HStack(spacing: KoeTokens.Spacing.sm) {
            if downloads.recoveryFailed {
                Button("重试") { Task { await downloads.recover() } }.disabled(downloads.isRecovering)
            } else if downloads.interrupted.contains(where: \.isSaved) {
                Button(DownloadAction.register.button) { Task { await downloads.recover() } }.disabled(downloads.isRecovering)
            }
            Button("知道了", action: downloads.dismissRecovery)
        }
    }
}

struct DownloadCommands: View {
    let downloads: DownloadModel
    let card: CardModel
    let network: NetworkSwitchModel

    var body: some View {
        Button("用 Wi-Fi 快传所选录音…") { downloads.start(from: card, switching: network) }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!downloads.canStart(from: card, switching: network))
        Button("用蓝牙下载所选录音") { downloads.start(from: card) }
            .keyboardShortcut("d")
            .disabled(!downloads.canStart(from: card))
        Button("取消全部下载", action: downloads.cancelAll)
            .keyboardShortcut(".")
            .disabled(!downloads.canCancelAll(behind: network))
    }
}
