import Foundation

public struct RecordingEntry: Equatable, Hashable, Sendable {
    public let index: String
    public let originalName: String
    public let recordedTime: String
    public let byteCount: UInt64
    public init(index: String, originalName: String, recordedTime: String, byteCount: UInt64) {
        self.index = index; self.originalName = originalName; self.recordedTime = recordedTime; self.byteCount = byteCount
    }
}

// Offline engineering safeguards, not claims about firmware capacity.
public enum ReceiveLimits {
    public static let maximumWindowCount = 5
    public static let maximumFrameBodyBytes = FrameDecoder.maximumBodyBytes
    public static let maximumListCount = 1000
    public static let maximumWindowFrames = 16
    public static let maximumWindowBodyBytes = 32768
    public static let maximumFileBytes: UInt64 = 128 * 1024 * 1024
}

public enum ListResponse {
    public static func decode(notifications: [Data], independentCount: Int?) throws -> [RecordingEntry] {
        guard let count = independentCount, (0...ReceiveLimits.maximumListCount).contains(count) else {
            throw ProtocolFailure.unknownCount
        }
        let records = try decodeRecords(notifications: notifications, maximumRecords: count)
        guard records.count == count else { throw ProtocolFailure.incompleteList }
        return records
    }

    // Count here means requested coverage, not the device's total. Exact repeats
    // from completed earlier windows may be observed again but never fill a hole.
    public static func decodeWindow(notifications: [Data], range: ClosedRange<Int>,
                                    previous: [RecordingEntry] = []) throws -> [RecordingEntry] {
        guard range.lowerBound >= 1, range.upperBound <= ReceiveLimits.maximumListCount,
              range.count <= ReceiveLimits.maximumWindowCount else { throw ProtocolFailure.invalidList }
        var oldByIndex: [String: RecordingEntry] = [:]
        var oldByName: [String: RecordingEntry] = [:]
        for old in previous {
            if let prior = oldByIndex[old.index], prior != old { throw ProtocolFailure.invalidList }
            if let prior = oldByName[old.originalName], prior != old { throw ProtocolFailure.invalidList }
            oldByIndex[old.index] = old; oldByName[old.originalName] = old
        }
        let records = try decodeRecords(notifications: notifications, maximumRecords: ReceiveLimits.maximumListCount)
        var current: [RecordingEntry] = []
        for entry in records {
            guard let index = Int(entry.index), String(index) == entry.index else { throw ProtocolFailure.invalidList }
            if let old = oldByName[entry.originalName], old != entry { throw ProtocolFailure.invalidList }
            if range.contains(index) { current.append(entry) }
            else {
                guard index < range.lowerBound, oldByIndex[entry.index] == entry else { throw ProtocolFailure.invalidList }
            }
        }
        guard Set(current.map(\.index)) == Set(range.map(String.init)) else { throw ProtocolFailure.incompleteList }
        var byIndex: [String: RecordingEntry] = [:]
        for entry in current { byIndex[entry.index] = entry }
        return range.compactMap { byIndex[String($0)] }
    }

    private static func decodeRecords(notifications: [Data], maximumRecords: Int) throws -> [RecordingEntry] {
        var decoder = FrameDecoder()
        var records: [RecordingEntry] = []
        var names: [String: RecordingEntry] = [:]
        var indexes: [String: String] = [:]
        var frameCount = 0
        var bodyCount = 0
        for notification in notifications {
            // Bound transient decoded-frame arrays even for a coalesced notification.
            for offset in stride(from: 0, to: notification.count, by: 512) {
                let start = notification.index(notification.startIndex, offsetBy: offset)
                let end = notification.index(start, offsetBy: min(512, notification.count - offset))
                for frame in try decoder.append(Data(notification[start..<end])) {
                    frameCount += 1; bodyCount += frame.body.count
                    guard frame.command == 0x0043,
                          frameCount <= ReceiveLimits.maximumWindowFrames,
                          bodyCount <= ReceiveLimits.maximumWindowBodyBytes,
                          let text = String(data: frame.body, encoding: .utf8) else { throw ProtocolFailure.invalidList }
                    for row in text.split(separator: ";", omittingEmptySubsequences: false) {
                        let trimmed = row.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty { continue }
                        let fields = trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                        guard fields.count == 4, isDecimal(fields[0]), isSafeName(fields[1]),
                              isDecimal(fields[3]), let size = UInt64(fields[3]),
                              size > 0, size <= ReceiveLimits.maximumFileBytes else { throw ProtocolFailure.invalidList }
                        let entry = RecordingEntry(index: fields[0], originalName: fields[1],
                                                   recordedTime: try normalizedTime(fields[2]), byteCount: size)
                        if let old = names[entry.originalName], old != entry { throw ProtocolFailure.invalidList }
                        if let old = indexes[entry.index], old != entry.originalName { throw ProtocolFailure.invalidList }
                        if names[entry.originalName] == nil { records.append(entry) }
                        names[entry.originalName] = entry
                        indexes[entry.index] = entry.originalName
                        guard records.count <= maximumRecords else { throw ProtocolFailure.incompleteList }
                    }
                }
            }
        }
        try decoder.finish()
        guard frameCount > 0 else { throw ProtocolFailure.timeout }
        return records
    }

    private static func isDecimal(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func isSafeName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func alphanumeric(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) }
        return (1...128).contains(bytes.count) && bytes.first.map(alphanumeric) == true &&
            !name.contains("..") && bytes.allSatisfy { alphanumeric($0) || [45, 46, 95].contains($0) }
    }

    private static func normalizedTime(_ text: String) throws -> String {
        let b = Array(text.utf8)
        let compact: String
        if b.count == 14 { compact = text }
        else if b.count == 19 && b[4] == 45 && b[7] == 45 && b[10] == 32 && b[13] == 58 && b[16] == 58 {
            compact = String(decoding: b.enumerated().filter { ![4,7,10,13,16].contains($0.offset) }.map(\.element), as: UTF8.self)
        } else { throw ProtocolFailure.invalidList }
        guard isDecimal(compact) else { throw ProtocolFailure.invalidList }
        let digits = Array(compact.utf8)
        func value(_ start: Int, _ length: Int) -> Int {
            digits[start..<(start + length)].reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        let year = value(0,4), month = value(4,2), day = value(6,2)
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year > 0, (1...12).contains(month), (1...days[month - 1]).contains(day),
              value(8,2) < 24, value(10,2) < 60, value(12,2) < 60 else { throw ProtocolFailure.invalidList }
        return compact
    }
}
