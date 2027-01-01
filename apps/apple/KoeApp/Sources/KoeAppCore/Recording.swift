import Foundation

/// A registered local copy, as the library page shows it.
public struct Recording: Identifiable, Equatable, Sendable {
    /// What a look at the file's name and size found. The audio is not read.
    public enum File: Sendable { case present, missing, needsReview }

    public let id: String
    /// The user's own title. `nil` until the recording has been renamed.
    public internal(set) var title: String?
    /// See `CardTime`. `nil` when the stored time cannot be read.
    let recordedAt: Date?
    /// `nil` for real recordings: the library does not store a duration.
    let seconds: Int?
    let byteCount: Int64
    public let file: File
}

/// Recordings of one day, week or month under a heading.
public struct RecordingGroup: Identifiable, Equatable, Sendable {
    public let title: String
    public let recordings: [Recording]
    public var id: String { title }

    /// Keeps the order given, which is newest first. Unknown times come last.
    static func groups(of recordings: [Recording], now: Date) -> [RecordingGroup] {
        let calendar = CardTime.calendar, today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let week = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today

        func title(_ time: Date) -> String {
            let day = calendar.startOfDay(for: time)
            if day > today { return "日期晚于今天" } // the card's clock was ahead
            if day == today { return "今天" }
            if day == yesterday { return "昨天" }
            if day >= week { return "本周" }
            return "\(calendar.component(.year, from: day))年\(calendar.component(.month, from: day))月"
        }

        var titles: [String] = [], members: [String: [Recording]] = [:], unknown: [Recording] = []
        for recording in recordings {
            guard let time = recording.recordedAt else { unknown.append(recording); continue }
            let heading = title(time)
            if members[heading] == nil { titles.append(heading) }
            members[heading, default: []].append(recording)
        }
        let dated = titles.map { RecordingGroup(title: $0, recordings: members[$0] ?? []) }
        return unknown.isEmpty ? dated : dated + [RecordingGroup(title: "时间未知", recordings: unknown)]
    }
}
