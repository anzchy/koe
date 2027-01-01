import Foundation

/// Times as the card's own clock showed them. The card stores no time zone, so a
/// reading is kept as if it were GMT and is never converted for display.
enum CardTime {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.firstWeekday = 2 // Monday
        return calendar
    }()

    /// Reads the 14 digits of `yyyyMMddHHmmss` or `yyyy-MM-dd HH:mm:ss`. `nil` when
    /// they are not a real date and time.
    static func date(_ text: String) -> Date? {
        let digits = text.utf8.filter { (48...57).contains($0) }.map { Int($0) - 48 }
        guard digits.count == 14 else { return nil }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        let parts = DateComponents(calendar: calendar, timeZone: .gmt, year: number(0..<4), month: number(4..<6), day: number(6..<8),
                                   hour: number(8..<10), minute: number(10..<12), second: number(12..<14))
        return parts.isValidDate ? parts.date : nil
    }

    /// The local clock in the same form, for comparing days.
    static func now(_ date: Date = .now, in zone: TimeZone = .current) -> Date {
        date.addingTimeInterval(TimeInterval(zone.secondsFromGMT(for: date)))
    }
}
