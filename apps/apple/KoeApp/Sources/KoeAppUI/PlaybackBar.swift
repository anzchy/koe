import KoeAppCore
import SwiftUI

/// Plays the selected recording, or says in one sentence why it cannot.
struct PlaybackBar: View {
    let player: PlayerModel
    let library: LibraryModel
    /// Where the slider is held. The sound moves when it is let go.
    @State private var held: TimeInterval?
    private let text = PlaybackText()

    var body: some View {
        Group {
            if case .failed(let problem) = player.phase {
                PlaybackProblemView(problem: problem, player: player, library: library)
            } else {
                VStack(spacing: KoeTokens.Spacing.md) {
                    progress
                    buttons
                }
            }
        }
        .padding(KoeTokens.Spacing.lg)
        .frame(maxWidth: .infinity)
        .background(KoeTokens.Palette.bgElevated.color, in: .rect(cornerRadius: KoeTokens.Radius.card))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("播放")
        .onChange(of: player.recording?.id) { held = nil }
    }

    private var shown: TimeInterval { held ?? player.position }

    private var progress: some View {
        HStack(spacing: KoeTokens.Spacing.sm) {
            Text(text.clock(shown)).accessibilityHidden(true)
            Slider(value: place, in: 0...(player.duration ?? 1)) { isHeld in
                if isHeld { held = player.position } else if let target = held {
                    held = nil
                    player.seek(to: target)
                }
            }
            .controlSize(.small)
            .disabled(!player.canMove)
            .accessibilityLabel("播放位置")
            .accessibilityValue(player.duration.map { text.spoken(shown, of: $0) } ?? "正在打开")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: player.skip(PlayerModel.skipLength)
                case .decrement: player.skip(-PlayerModel.skipLength)
                @unknown default: break
                }
            }
            Text(player.duration.map(text.clock) ?? "–:––").accessibilityHidden(true)
        }
        .font(KoeFont.timestamp)
        .foregroundStyle(KoeTokens.Palette.textSecondary.color)
    }

    /// The arrow keys change the value without holding the slider.
    private var place: Binding<TimeInterval> {
        Binding { min(shown, player.duration ?? 1) } set: { if held == nil { player.seek(to: $0) } else { held = $0 } }
    }

    private var buttons: some View {
        HStack(spacing: KoeTokens.Spacing.sm) {
            Button { player.skip(-PlayerModel.skipLength) } label: { Image(systemName: "gobackward.15") }
                .help("后退 15 秒")
                .accessibilityLabel("后退 15 秒")
                .disabled(!player.canMove)
            Button(action: player.toggle) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: KoeTokens.Spacing.lg)
            }
            .buttonStyle(KoePrimaryButtonStyle())
            .help(player.isPlaying ? "暂停（空格）" : "播放（空格）")
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
            .disabled(!player.canPlay)
            Button { player.skip(PlayerModel.skipLength) } label: { Image(systemName: "goforward.15") }
                .help("前进 15 秒")
                .accessibilityLabel("前进 15 秒")
                .disabled(!player.canMove)
            Spacer()
            RatePicker(player: player).pickerStyle(.menu).fixedSize().help("播放速度")
        }
    }
}

/// The playback speed, in the bar and in the menu.
struct RatePicker: View {
    let player: PlayerModel

    var body: some View {
        Picker("倍速", selection: Binding { player.rate } set: { player.setRate($0) }) {
            ForEach(PlayerModel.rates, id: \.self) { Text(PlaybackText().rate($0)) }
        }
    }
}

private struct PlaybackProblemView: View {
    let problem: PlaybackProblem
    let player: PlayerModel
    let library: LibraryModel

    var body: some View {
        HStack(spacing: KoeTokens.Spacing.md) {
            Label {
                Text(problem.message).font(KoeFont.body).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(KoeTokens.Palette.warningGraphic.color)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            switch problem.action {
            case .retry: Button("重试", action: player.retry)
            case .reloadLibrary: Button("重新读取录音库") { Task { await library.load(); player.retry() } }
            case .showInFinder: Button("在访达中显示") { if let recording = player.recording { library.showInFinder(recording) } }
            }
        }
    }
}

/// The menu for the selected recording's playback.
struct PlaybackCommands: View {
    let player: PlayerModel

    var body: some View {
        // No shortcut here: a menu would take the space away from text fields.
        // `PlaybackKeyMonitor` handles the key.
        Button(player.isPlaying ? "暂停" : "播放", action: player.toggle).disabled(!player.canPlay)
        Group {
            Button("后退 15 秒") { player.skip(-PlayerModel.skipLength) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("前进 15 秒") { player.skip(PlayerModel.skipLength) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
        }
        .disabled(!player.canMove)
        Divider()
        RatePicker(player: player)
    }
}
