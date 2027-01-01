import Foundation

public enum DownloadIssue: Error, Equatable, Sendable {
    case invalidSize, invalidTransfer, invalidOgg, missingCompletion, stalled, completionTimeout
    case storageFailure, cancelled, staleAttempt, sendUnconfirmed, reselectRequired, stateUnknown, busy, invalidOrder
    // The peer's reply does not follow the card's Wi-Fi protocol. This run only:
    // existing libraries accept a closed set of codes, so history keeps invalidTransfer.
    case unexpectedReply
    var recorded: DownloadIssue { self == .unexpectedReply ? .invalidTransfer : self }
}

public enum DownloadOgg {
    public static func validate(_ data: Data) throws {
        var offset = 0
        try validate { length in
            let end = min(data.count, offset + length)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }

    static func validate(read: (Int) throws -> Data) throws {
        var serial: UInt32?
        var sequence: UInt64 = 0
        var ended = false
        var continued = false
        while true {
            let header = Array(try read(27))
            if header.isEmpty { break }
            guard !ended, header.count == 27, Array(header[0..<4]) == [79,103,103,83], header[4] == 0 else { throw DownloadIssue.invalidOgg }
            let flags = header[5]
            guard flags & ~7 == 0, (flags & 1 != 0) == continued else { throw DownloadIssue.invalidOgg }
            let pageSerial = u32(header, 14), pageSequence = u32(header, 18)
            if let serial {
                guard serial == pageSerial, flags & 2 == 0 else { throw DownloadIssue.invalidOgg }
            } else {
                guard flags & 2 != 0 else { throw DownloadIssue.invalidOgg }
                serial = pageSerial
            }
            guard UInt64(pageSequence) == sequence else { throw DownloadIssue.invalidOgg }
            let table = Array(try read(Int(header[26])))
            guard table.count == Int(header[26]) else { throw DownloadIssue.invalidOgg }
            let size = table.reduce(0) { $0 + Int($1) }
            let payload = Array(try read(size))
            guard payload.count == size else { throw DownloadIssue.invalidOgg }
            var page = header + table + payload
            let expected = u32(page, 22)
            page.replaceSubrange(22..<26, with: [0,0,0,0])
            guard pageChecksum(page) == expected else { throw DownloadIssue.invalidOgg }
            if let last = table.last { continued = last == 255 }
            ended = flags & 4 != 0
            guard !ended || !continued else { throw DownloadIssue.invalidOgg }
            sequence += 1
        }
        guard sequence > 0, ended else { throw DownloadIssue.invalidOgg }
    }

    public static func pageChecksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x80000000 != 0 ? 0x04c11db7 : 0) }
        }
        return crc
    }

    static func u32(_ bytes: [UInt8], _ at: Int = 0) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << ($1 * 8) }
    }
}
