/// A sentence for VoiceOver. Two are different if the same thing has happened again.
public struct Announcement: Equatable, Sendable {
    public let text: String
    /// Not cut off by the next one.
    public let isImportant: Bool
    /// Counts what has happened, so that no repetition is lost between two updates of a view.
    let number: Int
}
