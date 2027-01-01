import Foundation

/// The wording for one recording, kept apart from the views that place it.
public struct RecordingText: Sendable {
    private let calendar: Calendar

    public init(timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    public func title(_ recording: Recording) -> String {
        if let title = recording.title, !title.allSatisfy(\.isWhitespace) { return title }
        return moment(recording) + " 的录音"
    }

    public func subtitle(_ recording: Recording) -> String {
        moment(recording) + " · " + duration(recording.seconds)
    }

    public func details(_ recording: Recording) -> String {
        subtitle(recording) + " · " + size(recording.byteCount)
    }

    /// One sentence for VoiceOver, instead of separate pieces of a row.
    public func spoken(_ recording: Recording) -> String {
        let time = parts(recording)
        return "\(title(recording))，\(time.month)月\(time.day)日\(time.hour)点\(time.minute)分，\(spokenDuration(recording.seconds))"
    }

    func duration(_ seconds: Int) -> String {
        let hours = seconds / 3_600, minutes = seconds / 60 % 60, rest = twoDigits(seconds % 60)
        return hours > 0 ? "\(hours):\(twoDigits(minutes)):\(rest)" : "\(minutes):\(rest)"
    }

    private func spokenDuration(_ seconds: Int) -> String {
        let hours = seconds / 3_600, minutes = seconds / 60 % 60
        if hours > 0 { return "\(hours)小时" + (minutes > 0 ? "\(minutes)分钟" : "") }
        return minutes > 0 ? "\(minutes)分钟" : "\(seconds)秒"
    }

    private func size(_ bytes: Int64) -> String {
        bytes < 1_000_000 ? "\((bytes + 500) / 1_000) KB" : String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }

    private func moment(_ recording: Recording) -> String {
        let time = parts(recording)
        return "\(time.month)月\(time.day)日 \(twoDigits(time.hour)):\(twoDigits(time.minute))"
    }

    private func parts(_ recording: Recording) -> (month: Int, day: Int, hour: Int, minute: Int) {
        let date = recording.recordedAt
        return (calendar.component(.month, from: date), calendar.component(.day, from: date),
                calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    }

    private func twoDigits(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
}
