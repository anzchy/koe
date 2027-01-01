import KoeAppCore
import SwiftUI

/// The cards found by the latest scan.
struct NearbyCardList: View {
    let card: CardModel

    var body: some View {
        if card.cards.isEmpty {
            ColumnNote(card.phase == .scanning ? "正在扫描…" : "还没有扫描到录音卡")
        } else {
            List(card.cards, selection: selection) { nearby in
                Label(nearby.name, systemImage: "sensor.tag.radiowaves.forward")
                    .font(KoeFont.listTitle)
                    .frame(minHeight: KoeTokens.Size.rowMinHeight)
            }
            .disabled(card.isBusy || card.connectedCard != nil)
            .accessibilityLabel("附近的录音卡")
        }
    }

    // Choosing a row only highlights it; connecting needs the button.
    private var selection: Binding<UUID?> {
        Binding { card.selected?.id } set: { id in
            if let nearby = card.cards.first(where: { $0.id == id }) { card.select(nearby) }
        }
    }
}

/// Scanning, pairing and the connection of one card.
struct CardView: View {
    let card: CardModel
    let downloads: DownloadModel
    let network: NetworkSwitchModel

    var body: some View {
        Group {
            if downloads.phase == .idle { content } else { DownloadPanel(downloads: downloads, network: network) }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear(perform: card.load)
            .onChange(of: card.phase) {
                AccessibilityNotification.Announcement(card.phase == .choosing ? "请选择录音卡" : card.phase.status).post()
            }
    }

    @ViewBuilder private var content: some View {
        if card.transport == .missing {
            CardPanel(title: "导入传输层配置",
                      note: "连接录音卡需要这项配置，只需导入一次。请把你已有的 32 位十六进制配置粘贴到下面。它只存入本机钥匙串，koe 不附带也不上传。",
                      card: card) {
                SecretForm(label: "传输层配置", button: "导入", isDemo: card.isDemo, submit: card.importTransport)
            }
        } else {
            switch card.phase {
            case .idle: idle
            case .scanning:
                CardPanel(title: "正在扫描附近的录音卡", note: "请保持卡上白灯闪烁。如果系统询问蓝牙权限，请选择允许。", isBusy: true, card: card) { cancel }
            case .choosing: choosing
            case .enteringKey:
                CardPanel(title: "输入录音卡密钥", note: "\(name) 的密钥。录音卡验证通过后，才会存入本机钥匙串。", card: card) {
                    SecretForm(label: "录音卡密钥", button: "验证并连接", isDemo: card.isDemo, cancel: card.cancel, submit: card.submitKey)
                }
                .id(card.selected?.id)
            case .connecting:
                CardPanel(title: "正在连接 \(name)", note: "正在连接并验证密钥。", isBusy: true, card: card) { cancel }
            case .connected(let connected):
                CardListPanel(card: card, connected: connected, downloads: downloads, network: network)
            case .problem(let problem):
                CardPanel(title: problem.title, note: problem.note, isProblem: true, card: card) {
                    CardProblemButtons(card: card, problem: problem)
                    if problem != .keychainUnreadable { cancel }
                }
            }
        }
    }

    private var name: String { card.selected?.name ?? "录音卡" }
    private var cancel: some View { Button("取消", action: card.cancel).keyboardShortcut(.cancelAction) }

    private var idle: some View {
        CardPanel(title: "连接录音卡", note: "请先关闭“得到”App，等卡上白灯闪烁，再开始扫描。", card: card) {
            Button("扫描录音卡", action: card.scan)
                .buttonStyle(KoePrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(card.transport != .ready)
        }
    }

    private var choosing: some View {
        CardPanel(title: card.selected?.name ?? "选择一张录音卡", note: "请核对名称，只连接自己的录音卡。", card: card) {
            if card.selected != nil {
                Button("连接", action: card.connectSelected)
                    .buttonStyle(KoePrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            Button("重新扫描", action: card.scan)
        }
    }
}

/// The step that helps with a problem, also used by the settings.
struct CardProblemButtons: View {
    let card: CardModel
    let problem: CardProblem
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button(problem.button, action: act)
            .buttonStyle(KoePrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(!card.canPerform(problem.action))
        if settings != nil { Button("重新扫描") { card.perform(.scanAgain) } }
    }

    private var settings: URL? {
        switch problem.action {
        case .openBluetoothSettings: URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")
        case .openPrivacySettings: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
        default: nil
        }
    }

    private func act() {
        if let settings { openURL(settings) } else { card.perform(problem.action) }
    }
}

/// One centred state: what is so, what to do, and the controls for it.
private struct CardPanel<Controls: View>: View {
    let title: String
    let note: String
    var isBusy = false
    var isProblem = false
    let card: CardModel
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(spacing: KoeTokens.Spacing.lg) {
            if isBusy {
                ProgressView().accessibilityHidden(true)
            } else {
                Image(systemName: isProblem ? "exclamationmark.triangle.fill" : "sensor.tag.radiowaves.forward")
                    .font(KoeFont.symbol)
                    .foregroundStyle(isProblem ? KoeTokens.Palette.warningGraphic.color : KoeTokens.Palette.textSecondary.color)
                    .accessibilityHidden(true)
            }
            VStack(spacing: KoeTokens.Spacing.tight) {
                Text(title).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                Text(note).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            VStack(spacing: KoeTokens.Spacing.sm) { controls }
            CardNoticeView(card: card)
        }
        .frame(maxWidth: KoeTokens.Size.guideWidth)
        .multilineTextAlignment(.center)
        .padding(KoeTokens.Spacing.xl)
    }
}
