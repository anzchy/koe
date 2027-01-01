#if DEBUG
import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeTransport

/// The recordings on a simulated card, and how it misbehaves while they are read.
struct DemoRecordings: Sendable {
    enum Fault: Sendable {
        /// The last row is missing.
        case cutOff
        /// The last page is never answered.
        case silent
        /// Every count differs from the one before.
        case changes
    }
    var entries: [RecordingEntry] = []
    var fault: Fault?

    /// Answers the two read commands like a card. `connection` numbers the connections:
    /// KoeKit opens a new one for each request.
    func reply(command: UInt16, body: Data, connection: Int) throws -> Data {
        switch command {
        case 0x42:
            let count = UInt32(entries.count + (fault == .changes ? connection : 0))
            let words: [UInt32] = [count, 1_000, 0]
            return try Frame(command: command, body: Data(words.flatMap(Self.bytes))).encoded()
        case 0x43:
            let request = Array(body)
            let first = Self.number(request, at: 0), last = Self.number(request, at: 4)
            var rows = Array(entries.dropFirst(first - 1).prefix(last - first + 1))
            if last >= entries.count {
                if fault == .silent { throw ProtocolFailure.timeout } // as the real radio reports it
                if fault == .cutOff { rows = Array(rows.dropLast()) }
            }
            var text = ""
            for (offset, row) in rows.enumerated() {
                text += "\(first + offset),\(row.originalName),\(row.recordedTime),\(row.byteCount);"
            }
            return try Frame(command: command, body: Data(text.utf8)).encoded()
        default: throw TransportFailure.forbiddenCommand
        }
    }

    /// What the card sends, by original name. The sizes have to match the list.
    var files: [String: Data] = [:]

    /// A file as the card sends it: its size, pieces that say where they end, and the end.
    /// With a limit it stops after that many bytes.
    static func packets(_ content: Data, upTo limit: Int? = nil) throws -> [Data] {
        let size = Data(bytes(UInt32(content.count))), last = min(content.count, limit ?? content.count)
        var packets = [try Frame(command: 0x0245, body: size).encoded()]
        var start = 0
        while start < last {
            let end = min(start + 4_096, last)
            let body = Data(bytes(UInt32(end))) + content.dropFirst(start).prefix(end - start)
            packets.append(try Frame(command: 0x0345, body: body).encoded())
            start = end
        }
        if limit == nil { packets.append(try Frame(command: 0x0445, body: size).encoded()) }
        return packets
    }

    private static func bytes(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
    private static func number(_ bytes: [UInt8], at index: Int) -> Int { Int(bytes[index]) | Int(bytes[index + 1]) << 8 }
}

/// The list of the connected demo card: `--demo=connect --card=connected --list=NAME`.
/// The README lists the names.
enum DemoLists {
    static func name(_ arguments: [String]) -> String {
        let option = "--list="
        return arguments.first { $0.hasPrefix(option) }.map { String($0.dropFirst(option.count)) } ?? "mixed"
    }

    static func recordings(_ name: String) -> DemoRecordings {
        let limit = ReceiveLimits.maximumFileBytes
        switch name {
        case "empty": return DemoRecordings()
        case "incomplete": return DemoRecordings(entries: mixed, fault: .cutOff)
        case "timeout": return DemoRecordings(entries: mixed, fault: .silent)
        case "changed": return DemoRecordings(entries: mixed, fault: .changes)
        case "many": return DemoRecordings(entries: (0..<1_000).map { entry($0, CardCopy.allCases[$0 % 2], hoursAgo: $0 * 5) })
        case "large": return DemoRecordings(entries: [entry(1, .notDownloaded, hoursAgo: 1, bytes: limit),
                                                      entry(2, .notDownloaded, hoursAgo: 2, bytes: limit + 20_000_000)])
        case "clock": return DemoRecordings(entries: [entry(1, .notDownloaded, hoursAgo: 1), entry(2, .notDownloaded, hoursAgo: -48),
                                                      entry(3, .notDownloaded, hoursAgo: 24 * 365 * 20)])
        default: return DemoRecordings(entries: mixed) // also "unavailable", "loading" and a mistyped one
        }
    }

    private static var mixed: [RecordingEntry] {
        (0..<12).map { entry($0, CardCopy.allCases[$0 % CardCopy.allCases.count], hoursAgo: $0 * 20, bytes: UInt64($0 + 1) * 1_300_000) }
    }

    /// The name ends with the state that `DemoLibrary` answers.
    private static func entry(_ number: Int, _ copy: CardCopy, hoursAgo: Int, bytes: UInt64 = 2_400_000) -> RecordingEntry {
        let calendar = CardTime.calendar, date = CardTime.now().addingTimeInterval(TimeInterval(-hoursAgo * 3_600))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let time = String(format: "%04d%02d%02d%02d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                          parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        return RecordingEntry(index: "\(number + 1)", originalName: "demo-\(number)-\(copy.rawValue)", recordedTime: time, byteCount: bytes)
    }
}

/// Reads the list of a demo that starts connected, through KoeKit and the simulated card.
struct DemoListReader: CardListReader {
    let card: DemoCard
    let neverAnswers: Bool

    func readList() async throws -> CardListRead {
        while neverAnswers { try await Task.sleep(for: .seconds(3_600)) }
        let access = try BluetoothCardAccess(radio: DemoRadio(cards: [card]))
        _ = try await access.discover()
        _ = try await access.connect(card.advertisement.id, device: DemoCards.sampleSecret, transport: DemoCards.sampleSecret)
        let read = try await access.readList()
        await access.disconnect()
        return read
    }
}

extension DemoLibrary: CardCopySource {
    func copies(of entries: [RecordingEntry], from card: IdentityEvidence) async throws -> [RecordingEntry: CardCopy] {
        _ = try await recordings() // throws the problem this demo shows
        var copies: [RecordingEntry: CardCopy] = [:]
        for entry in entries {
            let state = entry.originalName.split(separator: "-").last.map(String.init) ?? ""
            copies[entry] = CardCopy(rawValue: state) ?? .notDownloaded
        }
        return copies
    }
}
#endif
