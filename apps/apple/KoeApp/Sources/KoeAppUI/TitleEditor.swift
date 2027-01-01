import KoeAppCore
import SwiftUI

/// Keeps what was typed when saving fails, so it can be tried again.
struct TitleEditor: View {
    let library: LibraryModel
    let recording: Recording
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var isSaving = false
    @State private var hasFailed = false

    init(library: LibraryModel, recording: Recording) {
        self.library = library
        self.recording = recording
        _title = State(initialValue: recording.title ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: KoeTokens.Spacing.md) {
            Text("修改标题").font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
            TextField("标题", text: $title, prompt: Text("留空则按录制时间命名")).textFieldStyle(.roundedBorder)
            if hasFailed {
                Label("标题没有保存。请重试。", systemImage: "exclamationmark.triangle.fill")
                    .font(KoeFont.listSubtitle)
                    .foregroundStyle(KoeTokens.Palette.errorText.color)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: save).buttonStyle(KoePrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .disabled(isSaving)
        .padding(KoeTokens.Spacing.xl)
        .frame(width: KoeTokens.Size.guideWidth)
    }

    private func save() {
        isSaving = true
        Task {
            hasFailed = await !library.rename(recording.id, to: title)
            isSaving = false
            if !hasFailed { dismiss() }
        }
    }
}
