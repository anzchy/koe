import KoeAppCore
import SwiftUI

struct LibraryDetailView: View {
    let model: AppModel

    var body: some View {
        let library = model.library
        switch library.state {
        case .loading:
            Color.clear // the list column says that it is reading
        case .failed(let problem):
            LibraryProblemView(problem: problem, folder: library.folder) { Task { await model.load() } }
        case .ready where library.groups.isEmpty:
            FirstUseGuide(connect: model.connectCard)
        case .ready:
            if let recording = library.selectedRecording {
                RecordingHeader(library: library, player: model.player, recording: recording)
            } else {
                ColumnNote("选择一条录音")
            }
        }
    }
}

private struct RecordingHeader: View {
    let library: LibraryModel
    let player: PlayerModel
    let recording: Recording
    private let text = RecordingText()

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.lg) {
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.tight) {
                Text(text.title(recording)).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                Text(text.details(recording)).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            .textSelection(.enabled)
            if let state = text.fileState(recording.file), let advice = text.fileAdvice(recording.file) {
                Label {
                    VStack(alignment: .leading, spacing: KoeTokens.Spacing.xxs) {
                        Text(state).font(KoeFont.listTitle).foregroundStyle(KoeTokens.Palette.warningText.color)
                        Text(advice).font(KoeFont.body)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(KoeTokens.Palette.warningGraphic.color)
                }
                .accessibilityElement(children: .combine)
            }
            if recording.file == .present { PlaybackBar(player: player, library: library) }
            HStack(spacing: KoeTokens.Spacing.sm) {
                if recording.file == .missing { Button("重新读取录音库") { Task { await library.load() } } }
                RecordingActions(library: library, recording: recording)
            }
        }
        .padding(KoeTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The empty library: what to do first, and the page's only button.
private struct FirstUseGuide: View {
    let connect: () -> Void

    var body: some View {
        VStack(spacing: KoeTokens.Spacing.lg) {
            Image(systemName: "sensor.tag.radiowaves.forward")
                .font(KoeFont.symbol)
                .foregroundStyle(KoeTokens.Palette.textSecondary.color)
                .accessibilityHidden(true)
            VStack(spacing: KoeTokens.Spacing.tight) {
                Text("还没有录音").font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                Text("连接录音卡，把录音下载到本机。").font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            VStack(spacing: KoeTokens.Spacing.sm) {
                step(1, "连接录音卡", "等卡上白灯闪烁")
                step(2, "下载到本机", "完整校验后保存")
                step(3, "在本机回听", "不需要连着录音卡")
            }
            .frame(maxWidth: KoeTokens.Size.guideWidth)
            Button("连接录音卡", action: connect)
                .buttonStyle(KoePrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            Text("请先关闭“得到”App，避免占用录音卡连接。").font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        }
        .multilineTextAlignment(.center)
        .padding(KoeTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ number: Int, _ title: String, _ note: String) -> some View {
        HStack {
            Text("\(number). \(title)").font(KoeFont.body)
            Spacer()
            Text(note).font(KoeFont.listSubtitle).foregroundStyle(KoeTokens.Palette.textSecondary.color)
        }
        .accessibilityElement(children: .combine)
    }
}
