import Foundation
import KoeDownload

// Arbitrary text payload in a synthetic Ogg container, NOT Opus or playable audio.
// Small literal P0 vectors independently verify the CRC/validator; this helper is
// only for exact-size byte-weight/file-I/O tests, not evidence about device capacity.
public enum DownloadSyntheticOgg {
    public static func exactSize(_ total: Int) throws -> Data {
        guard total >= 56 else { throw DownloadIssue.invalidSize }
        var payloadSizes: [Int] = [], remaining = total
        while remaining > 65536 { payloadSizes.append(61440); remaining -= 61708 }
        if remaining % 256 == 27 { payloadSizes.append(0); remaining -= 28 }
        guard let final = (0...65024).first(where: { 28 + $0 + $0 / 255 == remaining }) else { throw DownloadIssue.invalidSize }
        payloadSizes.append(final)
        var result = Data()
        for (index, payloadSize) in payloadSizes.enumerated() {
            let table = [UInt8](repeating: 255, count: payloadSize / 255) + [UInt8(payloadSize % 255)]
            var page: [UInt8] = [79,103,103,83,0, (index == 0 ? 2 : 0) | (index == payloadSizes.count - 1 ? 4 : 0)]
            page += [UInt8](repeating: 0, count: 8)
            page += [0x78,0x56,0x34,0x12]
            page += (0..<4).map { UInt8(truncatingIfNeeded: UInt32(index) >> ($0 * 8)) }
            page += [0,0,0,0,UInt8(table.count)]
            page += table + [UInt8](repeating: 65, count: payloadSize)
            let crc = DownloadOgg.pageChecksum(page)
            page.replaceSubrange(22..<26, with: (0..<4).map { UInt8(truncatingIfNeeded: crc >> ($0 * 8)) })
            result.append(contentsOf: page)
        }
        guard result.count == total else { throw DownloadIssue.invalidSize }
        return result
    }
}
