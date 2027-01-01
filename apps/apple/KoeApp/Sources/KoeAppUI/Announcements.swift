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

    @MainActor func callAsFunction(_ announcement: Announcement?) {
        if let announcement { post(announcement.text, announcement.isImportant) }
    }
}

extension EnvironmentValues {
    /// Replaced by tests, which cannot hear VoiceOver.
    @Entry var announce = Announcer()
}

/// The card belongs to the main window and to the settings. Only one of them has it read.
struct CardAnnouncements: ViewModifier {
    let card: CardModel
    let isMainWindow: Bool
    @Environment(\.announce) private var announce

    func body(content: Content) -> some View {
        content.onChange(of: card.moment) { old, new in
            if isMainWindow == card.isReadByMainWindow { announce(new.announcement(after: old), isImportant: new.isImportant(after: old)) }
        }
    }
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
            .modifier(CardAnnouncements(card: card, isMainWindow: true))
            .onAppear { card.isReadByMainWindow = true }
            .onDisappear { card.isReadByMainWindow = false }
            .onChange(of: DownloadText().announcement(model.downloads.phase)) { _, text in
                announce(text, isImportant: model.downloads.phase.isProblem)
            }
            .onChange(of: model.downloads.earlierAnnouncement(behind: network)) { _, new in
                announce(new)
                if let new { model.downloads.hasRead(earlier: new) }
            }
            .onChange(of: model.library.announcement) { _, new in announce(new) }
            .onChange(of: model.player.announcement) { _, new in announce(new) }
    }
}
