import KoeAppCore
import SwiftUI

struct RecordingListView: View {
    @Bindable var library: LibraryModel

    var body: some View {
        switch library.state {
        case .loading:
            ProgressView("正在读取录音库…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            ColumnNote("录音暂时无法显示")
        case .ready where library.groups.isEmpty:
            ColumnNote("还没有录音")
        case .ready:
            List(selection: $library.selection) {
                ForEach(library.groups) { group in
                    Section(group.title) {
                        ForEach(group.recordings) { RecordingRow(recording: $0, isSelected: $0.id == library.selection) }
                    }
                }
            }
            .contextMenu(forSelectionType: Recording.ID.self) { ids in
                if let recording = library.recording(ids.first) { RecordingActions(library: library, recording: recording) }
            }
            .accessibilityLabel("录音列表")
        }
    }
}

private struct RecordingRow: View {
    let recording: Recording
    let isSelected: Bool
    private let text = RecordingText()

    var body: some View {
        HStack(spacing: KoeTokens.Spacing.md) {
            WaveformBadge()
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.xxs) {
                Text(text.title(recording)).font(KoeFont.listTitle).lineLimit(1)
                Text(text.subtitle(recording)).font(KoeFont.listSubtitle).foregroundStyle(KoeStyle.rowSubtitle(isSelected: isSelected))
            }
            if recording.file != .present {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(KoeTokens.Palette.warningGraphic.color)
            }
        }
        .frame(minHeight: KoeTokens.Size.rowMinHeight)
        .help(text.title(recording))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.spoken(recording))
    }
}

/// The mark in front of every recording, in the library and on the card.
struct WaveformBadge: View {
    var body: some View {
        Image(systemName: "waveform")
            .font(KoeFont.badgeSymbol)
            .foregroundStyle(KoeTokens.Palette.accent.color)
            .frame(width: KoeTokens.Size.badgeList, height: KoeTokens.Size.badgeList)
            .background(KoeTokens.Palette.accent.color.opacity(KoeTokens.Opacity.badgeFill),
                        in: .rect(cornerRadius: KoeTokens.Size.badgeList * KoeTokens.Size.badgeRadiusRatio))
    }
}
