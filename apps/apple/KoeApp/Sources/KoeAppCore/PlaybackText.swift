import Foundation

/// The wording of the playback bar.
public struct PlaybackText: Sendable {
    public init() {}

    public func clock(_ seconds: TimeInterval) -> String { RecordingText().duration(whole(seconds)) }

    /// `1×`, `1.25×`
    public func rate(_ rate: Double) -> String { String(format: "%g", rate) + "×" }

    public func spoken(_ position: TimeInterval, of duration: TimeInterval) -> String {
        spoken(whole(position)) + "，共" + spoken(whole(duration))
    }

    /// Rounded down. A time that cannot be is 0.
    private func whole(_ seconds: TimeInterval) -> Int { max(0, Int(exactly: seconds.rounded(.down)) ?? 0) }

    private func spoken(_ seconds: Int) -> String {
        let parts = [(seconds / 3_600, "小时"), (seconds / 60 % 60, "分"), (seconds % 60, "秒")].filter { $0.0 > 0 }
        return parts.isEmpty ? "0秒" : parts.map { "\($0.0)\($0.1)" }.joined()
    }
}

extension PlayerModel {
    /// Read by VoiceOver when it appears.
    public var announcement: Announcement? {
        guard case .failed(let problem) = phase else { return nil }
        return Announcement(text: problem.message, isImportant: true, number: failures)
    }
}
