import Foundation

/// The wording for one recording, kept apart from the views that place it.
public struct RecordingText: Sendable {
    public init() {}

    public static let titleNotSaved = "标题没有保存。请重试。"

    public func title(_ recording: Recording) -> String {
        if let title = recording.title, !title.allSatisfy(\.isWhitespace) { return title }
        return recording.recordedAt == nil ? "未命名的录音" : moment(recording) + " 的录音"
    }

    /// The row's second line. A problem with the file takes the place of its length.
    public func subtitle(_ recording: Recording) -> String {
        moment(recording) + " · " + (fileState(recording.file) ?? recording.seconds.map(duration) ?? size(recording.byteCount))
    }

    public func details(_ recording: Recording) -> String {
        let year = recording.recordedAt.map { "\(CardTime.calendar.component(.year, from: $0))年" } ?? ""
        return ([year + moment(recording)] + [recording.seconds.map(duration), size(recording.byteCount)].compactMap { $0 })
            .joined(separator: " · ")
    }

    /// One sentence for VoiceOver, instead of separate pieces of a row.
    public func spoken(_ recording: Recording) -> String {
        let time = parts(recording).map { "\($0.month)月\($0.day)日\($0.hour)点\($0.minute)分" } ?? "时间未知"
        let length = recording.seconds.map(spokenDuration) ?? size(recording.byteCount)
        return [title(recording), time, length, fileState(recording.file)].compactMap { $0 }.joined(separator: "，")
    }

    /// `nil` when nothing is wrong with the file.
    public func fileState(_ file: Recording.File) -> String? {
        switch file {
        case .present: nil
        case .missing: "文件缺失"
        case .needsReview: "待重验"
        }
    }

    public func fileAdvice(_ file: Recording.File) -> String? {
        switch file {
        case .present: nil
        case .missing: "找不到这条录音的文件。请把文件放回录音文件夹，然后重新读取录音库。"
        case .needsReview: "这条录音的文件和保存时不一样，暂时不能确认是否完整。请在访达中查看，不要删除。"
        }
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

    /// Only an empty file is "0 KB".
    func size(_ bytes: Int64) -> String {
        guard bytes < 1_000_000 else { return String(format: "%.1f MB", Double(bytes) / 1_000_000) }
        return "\(bytes > 0 ? max(1, (bytes + 500) / 1_000) : 0) KB"
    }

    private func moment(_ recording: Recording) -> String {
        guard let time = parts(recording) else { return "时间未知" }
        return "\(time.month)月\(time.day)日 \(twoDigits(time.hour)):\(twoDigits(time.minute))"
    }

    private func parts(_ recording: Recording) -> (month: Int, day: Int, hour: Int, minute: Int)? {
        guard let date = recording.recordedAt else { return nil }
        let calendar = CardTime.calendar
        return (calendar.component(.month, from: date), calendar.component(.day, from: date),
                calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    }

    private func twoDigits(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
}
