import KoeAppCore
import SwiftUI

struct RecordingListView: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.libraryIsEmpty {
            ColumnNote("还没有录音")
        } else {
            List(model.recordings, selection: $model.selection) { RecordingRow(recording: $0) }
                .accessibilityLabel("录音列表")
        }
    }
}

private struct RecordingRow: View {
    let recording: Recording
    private let text = RecordingText()

    var body: some View {
        HStack(spacing: KoeTokens.Spacing.md) {
            Image(systemName: "waveform")
                .font(KoeFont.badgeSymbol)
                .foregroundStyle(KoeTokens.Palette.accent.color)
                .frame(width: KoeTokens.Size.badgeList, height: KoeTokens.Size.badgeList)
                .background(KoeTokens.Palette.accent.color.opacity(KoeTokens.Opacity.badgeFill),
                            in: .rect(cornerRadius: KoeTokens.Size.badgeList * KoeTokens.Size.badgeRadiusRatio))
            VStack(alignment: .leading, spacing: KoeTokens.Spacing.xxs) {
                Text(text.title(recording)).font(KoeFont.listTitle).lineLimit(1)
                Text(text.subtitle(recording)).font(KoeFont.listSubtitle).foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: KoeTokens.Size.rowMinHeight)
        .help(text.title(recording))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.spoken(recording))
    }
}
