import KoeAppCore
import SwiftUI

/// Has VoiceOver read a sentence. What it says is decided in KoeAppCore.
struct Announcer {
    /// An important one is not cut off by the next, such as the progress of a list.
    var post: @MainActor (_ text: String, _ isImportant: Bool) -> Void = { text, isImportant in
        var words = AttributedString(text)
        if isImportant { words.accessibilitySpeechAnnouncementPriority = .high }
        AccessibilityNotification.Announcement(words).post()
    }

    @MainActor func callAsFunction(_ text: String?, isImportant: Bool = false) {
        if let text { post(text, isImportant) }
    }
}

extension EnvironmentValues {
    /// Replaced by tests, which cannot hear VoiceOver.
    @Entry var announce = Announcer()
}

/// What can happen while another page is shown. Only the main window reads it, so nothing is
/// read twice; each view reads only what belongs to its own form.
struct MainAnnouncements: ViewModifier {
    let model: AppModel
    let card: CardModel
    let network: NetworkSwitchModel
    @Environment(\.announce) private var announce

    func body(content: Content) -> some View {
        content
            .onChange(of: card.moment) { old, new in
                announce(new.announcement(after: old), isImportant: new.isImportant)
            }
            .onChange(of: DownloadText().announcement(model.downloads.phase)) { _, text in announce(text) }
            .onChange(of: model.downloads.earlierAnnouncement(behind: network)) { _, text in announce(text) }
            .onChange(of: model.library.announcement) { _, text in announce(text, isImportant: true) }
            .onChange(of: model.player.announcement) { _, text in announce(text, isImportant: true) }
    }
}
