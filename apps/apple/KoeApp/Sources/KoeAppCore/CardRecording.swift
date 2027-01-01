import Foundation
import KoeProtocol

/// What the library knows about a recording on the card. None of these compares contents.
/// Raw values are also used by the demo lists.
public enum CardCopy: String, CaseIterable, Sendable {
    case notDownloaded, inLibrary
    /// Registered, but the file is gone.
    case fileMissing
    /// Registered, but the file is no longer the one that was saved.
    case needsCheck
    /// An earlier download was not settled; there may be a complete file.
    case unsettled
    /// An earlier download ended without a file. It can be downloaded from the start.
    case interrupted
}

extension RecordingEntry {
    /// Name, time and size, without the place in the list.
    var recordingID: CardRecording.ID { CardRecording.ID(name: originalName, time: recordedTime, byteCount: byteCount) }
}

/// A recording time that cannot be right. It is only hinted at: koe never sets the
/// card's clock and never changes a recorded time (ADR 0001).
public enum ClockDoubt: Sendable {
    case ahead, tooEarly

    /// Small differences between two correct clocks are normal.
    static let tolerance: TimeInterval = 5 * 60
    /// Clocks that were never set usually start in 1970 or 2000.
    static let earliestYear = 2020
    private static let earliest = CardTime.date("\(earliestYear)0101000000") ?? .distantPast

    /// `now` is the local clock in the form of `CardTime.now`.
    init?(_ recordedAt: Date, now: Date) {
        if recordedAt > now.addingTimeInterval(Self.tolerance) { self = .ahead; return }
        guard recordedAt < Self.earliest else { return nil }
        self = .tooEarly
    }
}

/// One recording on the connected card, as the list shows it.
public struct CardRecording: Identifiable, Equatable, Sendable {
    /// Name, time and size. The place in the list is not part of it: that changes.
    public struct ID: Hashable, Sendable {
        let name: String
        let time: String
        let byteCount: UInt64
    }

    let entry: RecordingEntry
    /// `nil` while the library has not answered.
    public internal(set) var copy: CardCopy?
    public let clockDoubt: ClockDoubt?
    /// The same recording in the form that the library's wording takes.
    let shown: Recording

    init(_ entry: RecordingEntry, now: Date) {
        self.entry = entry
        let time = CardTime.date(entry.recordedTime)
        clockDoubt = time.flatMap { ClockDoubt($0, now: now) }
        shown = Recording(id: entry.originalName, title: nil, recordedAt: time, seconds: nil,
                          byteCount: Int64(clamping: entry.byteCount), file: .present)
    }

    public var id: ID { entry.recordingID }
    public var isTooLarge: Bool { entry.byteCount > ReceiveLimits.maximumFileBytes }
}

/// Recordings of one day, week or month, like in the library.
public struct CardSection: Identifiable, Equatable, Sendable {
    public let title: String
    public let recordings: [CardRecording]
    public var id: String { title }

    /// Keeps the order given. Names are unique in every list that KoeKit returns.
    static func sections(of recordings: [CardRecording], now: Date) -> [CardSection] {
        var byName: [String: CardRecording] = [:]
        for recording in recordings { byName[recording.entry.originalName] = recording }
        return RecordingGroup.groups(of: recordings.map(\.shown), now: now).map { group in
            CardSection(title: group.title, recordings: group.recordings.compactMap { byName[$0.id] })
        }
    }
}
