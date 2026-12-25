import Foundation
import Testing
import KoeProtocol
import KoeDownload
import KoeTestSupport

func downloadU32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
func downloadSizeFrame(_ count: UInt32 = 73) throws -> Data { try Frame(command: 0x0245, body: downloadU32(count)).encoded() }
func downloadDataFrame(_ data: Data, end: UInt32) throws -> Data { try Frame(command: 0x0345, body: downloadU32(end) + data).encoded() }
func downloadDoneFrame(_ count: UInt32 = 73) throws -> Data { try Frame(command: 0x0445, body: downloadU32(count)).encoded() }

@Suite struct DownloadTimingTests {
    @Test func timelyCompletionSignalDoesNotTimeOutWhileWindowClosesLater() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try SyntheticHex.decode(downloadContract().expected_hex)
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        try receiver.feed(downloadSizeFrame() + downloadDataFrame(bytes, end: 73), at: .zero)
        try receiver.feed(downloadDoneFrame(), at: .seconds(4))
        let copy = try receiver.finishWindow(at: .seconds(20))
        #expect(try Data(contentsOf: copy.location) == bytes)
    }

    @Test func completionHasIndependentFiveSecondsAndLateSignalCannotReviveFailure() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try SyntheticHex.decode(downloadContract().expected_hex)
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        try receiver.feed(downloadSizeFrame() + downloadDataFrame(bytes, end: 73), at: .seconds(9))
        #expect(throws: DownloadIssue.completionTimeout) { try receiver.checkTime(at: .seconds(14)) }
        #expect(throws: DownloadIssue.completionTimeout) { try receiver.feed(downloadDoneFrame(), at: .seconds(14)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func duplicateDataNeverExtendsStallDeadline() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        let block = try downloadDataFrame(Data([79]), end: 1)
        try receiver.feed(downloadSizeFrame() + block, at: .zero)
        try receiver.feed(block, at: .seconds(9))
        #expect(receiver.received == 1)
        #expect(throws: DownloadIssue.stalled) { try receiver.checkTime(at: .seconds(10)) }
    }

    @Test func slowForwardProgressHasNoTotalTransferDeadline() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try SyntheticHex.decode(downloadContract().expected_hex)
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        try receiver.feed(downloadSizeFrame(), at: .zero)
        for (index, byte) in bytes.enumerated() {
            try receiver.feed(downloadDataFrame(Data([byte]), end: UInt32(index + 1)), at: .seconds(index * 9))
        }
        try receiver.feed(downloadDoneFrame(), at: .seconds(72 * 9 + 1))
        #expect(try receiver.finishWindow(at: .seconds(72 * 9 + 2)).byteCount == 73)
    }
    @Test func duplicateAtFourthSecondAfterFullCoverageStillTimesOutAtFifthSecond() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        try receiver.feed(downloadSizeFrame() + downloadDataFrame(raw, end: 73), at: .zero)
        try receiver.feed(downloadDataFrame(raw, end: 73), at: .seconds(4))
        #expect(receiver.received == 73)
        #expect(receiver.deadline == .seconds(5))
        #expect(throws: DownloadIssue.completionTimeout) { try receiver.checkTime(at: .seconds(5)) }
        #expect(throws: DownloadIssue.completionTimeout) { try receiver.feed(downloadDoneFrame(), at: .seconds(5)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

}
