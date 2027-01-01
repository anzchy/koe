import KoeAppCore
import SwiftUI

/// The middle column of the card page: the nearby cards, then the connected card's recordings.
struct CardColumn: View {
    let card: CardModel
    let downloads: DownloadModel

    var body: some View {
        if downloads.phase != .idle {
            DownloadList(downloads: downloads)
        } else if card.connectedCard != nil {
            CardRecordingList(list: card.list)
        } else {
            NearbyCardList(card: card)
        }
    }
}

private struct CardRecordingList: View {
    @Bindable var list: CardListModel

    var body: some View {
        if list.recordings.isEmpty {
            ColumnNote(list.message?.title ?? "还没有读取清单")
        } else {
            // The system list brings the arrow keys, ⌘ and ⇧ clicks, and ⌘A.
            List(selection: $list.selection) {
                ForEach(list.sections) { section in
                    Section(section.title) {
                        ForEach(section.recordings) { recording in
                            CardRecordingRow(list: list, recording: recording)
                                .selectionDisabled(!list.canPick(recording))
                        }
                    }
                }
            }
            .accessibilityLabel("卡上录音")
            .safeAreaInset(edge: .bottom, spacing: 0) { SelectionBar(list: list) }
        }
    }
}

private struct CardRecordingRow: View {
    let list: CardListModel
    let recording: CardRecording

    var body: some View {
        HStack(spacing: KoeTokens.Spacing.md) {
            WaveformBadge()
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.xxs) {
                Text(recording.title).font(KoeFont.listTitle).lineLimit(1)
                Text(list.subtitle(of: recording))
                    .font(KoeFont.listSubtitle)
                    .foregroundStyle(KoeStyle.rowSubtitle(isSelected: list.selection.contains(recording.id)))
            }
            Spacer(minLength: 0)
            if let symbol {
                Image(systemName: symbol.name).foregroundStyle(symbol.color.color)
            }
        }
        .frame(minHeight: KoeTokens.Size.rowMinHeight)
        .help(list.subtitle(of: recording))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(list.spoken(recording))
    }

    // The same facts are in the second line, so nothing depends on the color.
    private var symbol: (name: String, color: KoeColorValue)? {
        if recording.copy == .inLibrary { return ("checkmark.circle.fill", KoeTokens.Palette.successGraphic) }
        let isOrdinary = [nil, .notDownloaded, .interrupted].contains(recording.copy)
        if isOrdinary, !recording.isTooLarge, recording.clockDoubt == nil { return nil }
        return ("exclamationmark.triangle.fill", KoeTokens.Palette.warningGraphic)
    }
}

/// How much is selected. The button that downloads it is in the detail column.
private struct SelectionBar: View {
    let list: CardListModel
    @Environment(\.announce) private var announce

    var body: some View {
        HStack(spacing: KoeTokens.Spacing.sm) {
            Text(list.selectionText).font(KoeFont.listSubtitle)
            Spacer(minLength: 0)
            Button("全选未下载项", action: { announce(list.selectAllNew()) }).disabled(list.newCount == 0)
        }
        .padding(.horizontal, KoeTokens.Spacing.md)
        .padding(.vertical, KoeTokens.Spacing.sm)
        .background(.bar)
    }
}

/// The connected card: what is known about its list, and what can be done.
struct CardListPanel: View {
    let card: CardModel
    let connected: ConnectedCard
    let downloads: DownloadModel
    let network: NetworkSwitchModel
    @Environment(\.announce) private var announce

    var body: some View {
        let list = card.list
        ScrollView {
            VStack(spacing: KoeTokens.Spacing.lg) {
                symbol(list.message)
                VStack(spacing: KoeTokens.Spacing.tight) {
                    Text(connected.name).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                    Text("已连接 · 固件 \(connected.firmware)").font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
                }
                status(list)
                if !list.explanations.isEmpty { explanations(list.explanations) }
                VStack(spacing: KoeTokens.Spacing.sm) {
                    // A list with a message has nothing selected, so there is never a second main button.
                    if let choice = list.choice, downloads.canStart(from: card) {
                        start(choice.count)
                    }
                    if let message = list.message, let action = message.action, let title = message.button {
                        Button(title) { list.perform(action) }
                            .buttonStyle(KoePrimaryButtonStyle())
                            .keyboardShortcut(.defaultAction)
                    }
                    if list.message?.action != .readAgain {
                        Button("重新读取清单", action: list.refresh).disabled(!list.canRefresh)
                    }
                    Button("断开录音卡", action: card.disconnect)
                    SettingsLink { Text("管理密钥…") }
                }
                CardNoticeView(card: card)
            }
            .frame(maxWidth: KoeTokens.Size.guideWidth)
            .multilineTextAlignment(.center)
            .padding(KoeTokens.Spacing.xl)
            .frame(maxWidth: .infinity)
        }
        .onAppear(perform: list.load)
        .onChange(of: announcement) { _, text in announce(text) }
    }

    /// Wi-Fi first, where it can be used. It asks before anything changes.
    @ViewBuilder private func start(_ count: Int) -> some View {
        if downloads.offersWiFi(from: card, switching: network) {
            Button("用 Wi-Fi 快传 \(count) 条…") { downloads.start(from: card, switching: network) }
                .buttonStyle(KoePrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!downloads.canStart(from: card, switching: network))
            Text("需要让 Mac 临时加入卡热点。适合较长或较多的录音。").font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            Button("用蓝牙下载 \(count) 条") { downloads.start(from: card) }
        } else {
            Button("用蓝牙下载 \(count) 条") { downloads.start(from: card) }
                .buttonStyle(KoePrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            NetworkResultLink(network: network)
        }
    }

    private var announcement: String { card.list.message?.title ?? card.list.summary }

    @ViewBuilder private func symbol(_ message: CardListMessage?) -> some View {
        if message?.isBusy == true {
            ProgressView().accessibilityHidden(true)
        } else {
            let isProblem = message?.isProblem == true
            Image(systemName: isProblem ? "exclamationmark.triangle.fill" : "sensor.tag.radiowaves.forward")
                .font(KoeFont.symbol)
                .foregroundStyle(isProblem ? KoeTokens.Palette.warningGraphic.color : KoeTokens.Palette.textSecondary.color)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func status(_ list: CardListModel) -> some View {
        if let message = list.message {
            VStack(spacing: KoeTokens.Spacing.tight) {
                Text(message.title).font(KoeFont.listTitle)
                Text(message.note).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
        } else if list.state == .complete {
            Text(list.summary).font(KoeFont.body)
        }
    }

    private func explanations(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.sm) {
            ForEach(lines, id: \.self) { line in
                Label(line, systemImage: "info.circle").font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

/// The menu for the list of the connected card.
struct CardListCommands: View {
    let list: CardListModel
    @Environment(\.announce) private var announce

    var body: some View {
        Button("重新读取清单", action: list.refresh)
            .keyboardShortcut("r")
            .disabled(!list.canRefresh)
        Divider()
        Button("全选未下载项") { announce(list.selectAllNew()) }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(list.newCount == 0)
        Button("取消选择") { list.selection = [] }
            .disabled(list.choice == nil)
    }
}
