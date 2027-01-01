import AppKit
import KoeAppCore
import SwiftUI

/// The menu for the library and its selected recording.
struct LibraryCommands: View {
    let library: LibraryModel

    var body: some View {
        Button("重新读取录音库") { Task { await library.load() } }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        Divider()
        RecordingActions(library: library, recording: library.selectedRecording, hasShortcuts: true)
    }
}

/// The same actions in the menu bar, the context menu and the detail page.
struct RecordingActions: View {
    let library: LibraryModel
    let recording: Recording?
    var hasShortcuts = false

    var body: some View {
        Group {
            Button("修改标题…") { library.renaming = recording }
                .keyboardShortcut(hasShortcuts ? KeyboardShortcut("t", modifiers: [.command, .shift]) : nil)
            Button("在访达中显示") { if let recording { library.showInFinder(recording) } }
                .keyboardShortcut(hasShortcuts ? KeyboardShortcut("r", modifiers: [.command, .option]) : nil)
        }
        .disabled(recording == nil)
    }
}

extension LibraryModel {
    func showInFinder(_ recording: Recording) {
        Task {
            switch await revealTarget(for: recording.id) {
            case .file(let file): NSWorkspace.shared.activateFileViewerSelecting([file])
            case .folder(let folder): NSWorkspace.shared.open(folder)
            case nil: break // the model says why
            }
        }
    }
}
