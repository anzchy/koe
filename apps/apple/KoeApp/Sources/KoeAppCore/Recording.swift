import Foundation

/// A registered local copy, as the library page shows it.
public struct Recording: Identifiable, Equatable, Sendable {
    public let id: String
    /// The user's own title. `nil` until the recording has been renamed.
    public let title: String?
    public let recordedAt: Date
    public let seconds: Int
    public let byteCount: Int64

    public init(id: String, title: String?, recordedAt: Date, seconds: Int, byteCount: Int64) {
        self.id = id
        self.title = title
        self.recordedAt = recordedAt
        self.seconds = seconds
        self.byteCount = byteCount
    }
}
