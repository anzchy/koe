import AppKit
import KoeAppCore
import SwiftUI

/// Stands in for the library while it cannot be opened: what happened, what to
/// do, and where the folder is. Nothing here creates, moves or deletes files.
struct LibraryProblemView: View {
    let problem: LibraryProblem
    let folder: URL?
    let retry: () -> Void

    var body: some View {
        VStack(spacing: KoeTokens.Spacing.lg) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(KoeFont.symbol)
                .foregroundStyle(KoeTokens.Palette.warningGraphic.color)
                .accessibilityHidden(true)
            VStack(spacing: KoeTokens.Spacing.tight) {
                Text(problem.title).font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                Text(problem.advice).font(KoeFont.body).foregroundStyle(KoeTokens.Palette.textSecondary.color)
            }
            .frame(maxWidth: KoeTokens.Size.guideWidth)
            if let folder {
                Text("文件夹：" + (folder.path as NSString).abbreviatingWithTildeInPath)
                    .font(KoeFont.listSubtitle)
                    .foregroundStyle(KoeTokens.Palette.textSecondary.color)
                    .textSelection(.enabled)
            }
            HStack(spacing: KoeTokens.Spacing.sm) {
                switch problem.action {
                case .retry:
                    primary("重试", action: retry)
                case .showInFinder:
                    Button("重试", action: retry)
                    primary("在访达中显示") { if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) } }
                        .disabled(folder == nil)
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(KoeTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(KoePrimaryButtonStyle()).keyboardShortcut(.defaultAction)
    }
}
