import Foundation

/// The wording of the playback bar.
public struct PlaybackText: Sendable {
    public init() {}

    public func clock(_ seconds: TimeInterval) -> String { RecordingText().duration(Int(seconds)) }

    /// `1×`, `1.25×`
    public func rate(_ rate: Double) -> String { String(format: "%g", rate) + "×" }

    public func spoken(_ position: TimeInterval, of duration: TimeInterval) -> String {
        spoken(Int(position)) + "，共" + spoken(Int(duration))
    }

    private func spoken(_ seconds: Int) -> String {
        let parts = [(seconds / 3_600, "小时"), (seconds / 60 % 60, "分"), (seconds % 60, "秒")].filter { $0.0 > 0 }
        return parts.isEmpty ? "0秒" : parts.map { "\($0.0)\($0.1)" }.joined()
    }
}
