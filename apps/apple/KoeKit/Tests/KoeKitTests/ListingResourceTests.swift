import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport

private struct PayloadAdapter: ListingAdapter {
    let payloads: [Data]
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 1) }
    func window(_ request: ListingWindowRequest) -> ListingWindowReply { ListingWindowReply(request: request, notifications: payloads) }
}
private func uncheckedListFrame(_ body: Data) -> Data {
    var bytes: [UInt8] = [0xfc,0xfc,0xfc,0xfc,0x43,0, UInt8(truncatingIfNeeded: body.count), UInt8(truncatingIfNeeded: body.count >> 8)]
    bytes += body
    let crc = CRC32.checksum(bytes)
    bytes += (0..<4).map { UInt8(truncatingIfNeeded: crc >> ($0 * 8)) }
    return Data(bytes)
}
private let resourceRow = "1,synthetic,20260101000000,73;"
private func checkPayloads(_ frames: [Data]) async throws -> ListingReadResult {
    try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: PayloadAdapter(payloads: frames)).refresh()
}

@Suite struct ListingResourceTests {
    @Test(arguments: [8191, 8192, 8193])
    func frameBodyLimitIsIndependentOfWindowBytesAndFrameCount(size: Int) async throws {
        let row = Data(resourceRow.utf8)
        let body = row + Data(repeating: 32, count: size - row.count)
        let result = try await checkPayloads([uncheckedListFrame(body)])
        #expect(result.isDownloadReady == (size <= 8192))
        if size > 8192 { #expect(result.failure == .protocolFailure(.oversizedBody)) }
    }

    @Test(arguments: [15, 16, 17])
    func frameCountIncludesIdenticalDuplicates(count: Int) async throws {
        let frame = try Frame(command: 0x43, body: Data(resourceRow.utf8)).encoded()
        let result = try await checkPayloads(Array(repeating: frame, count: count))
        #expect(result.isDownloadReady == (count <= 16))
        if count <= 16 { #expect(result.snapshot.entries.count == 1) }
        else { #expect(result.failure == .protocolFailure(.invalidList)) }
    }

    @Test(arguments: [32767, 32768, 32769])
    func windowBytesIncludePaddingWithOtherLimitsLegal(size: Int) async throws {
        var body = Data(resourceRow.utf8)
        body += Data(repeating: 32, count: size - body.count)
        var frames: [Data] = []
        for offset in stride(from: 0, to: body.count, by: 8192) {
            frames.append(try Frame(command: 0x43, body: body.subdata(in: offset..<min(offset + 8192, body.count))).encoded())
        }
        #expect(frames.count < 16)
        let result = try await checkPayloads(frames)
        #expect(result.isDownloadReady == (size <= 32768))
        if size > 32768 { #expect(result.failure == .protocolFailure(.invalidList)) }
    }

    @Test(arguments: [4, 5, 6])
    func perRequestWindowLimitIsNotTheTotalOrSingleFileLimit(width: Int) async throws {
        let adapter = ListingScript(total: 10)
        let result = try await RecordingListing(sessions: SessionStub(context: listingSession()), adapter: adapter,
            configuration: ListingConfiguration(windowSize: width)).refresh()
        #expect(result.isDownloadReady == (width <= 5))
        if width <= 5 { #expect(await adapter.ranges().allSatisfy { $0.count <= width }) }
        else {
            #expect(result.failure == .invalidConfiguration)
            #expect(await adapter.ranges().isEmpty)
        }
    }

    @Test(arguments: [UInt64(134217727), 134217728, 134217729])
    func singleFileSizeIsOnlyMetadataHere(size: UInt64) async throws {
        let data = try Frame(command: 0x43, body: Data("1,synthetic,20260101000000,\(size);".utf8)).encoded()
        let result = try await checkPayloads([data])
        // A larger recording is listed too; ListingOversizedTests shows that it cannot be selected.
        #expect(result.isDownloadReady && result.snapshot.entries.map(\.byteCount) == [size])
    }

    @Test(arguments: ["20240229123456", "2024-02-29 12:34:56"])
    func bothDateFormatsAreSyntheticRegressionOnly(stamp: String) async throws {
        let data = try Frame(command: 0x43, body: Data("1,synthetic,\(stamp),73;".utf8)).encoded()
        let result = try await checkPayloads([data])
        #expect(result.isDownloadReady)
        #expect(result.snapshot.entries.first?.recordedTime == "20240229123456")
    }

    @Test(arguments: ["20230229123456", "19000229000000", "2024-02-30 00:00:00", "2024-13-01 00:00:00",
                      "20240101240000", "20240101006000", "20240101000060", "2024-01-01T00:00:00", "00000101000000"])
    func illegalCalendarAndFormatCannotAuthorize(stamp: String) async throws {
        let data = try Frame(command: 0x43, body: Data("1,synthetic,\(stamp),73;".utf8)).encoded()
        let result = try await checkPayloads([data])
        #expect(!result.isDownloadReady)
        #expect(result.failure == .protocolFailure(.invalidList))
    }

    @Test func sameNameAndConflictingMetadataNeverProvidesDownloadTargets() async throws {
        let frame = try Frame(command: 0x43, body: Data("1,synthetic,20260101000000,73;2,synthetic,20260101000000,74;".utf8)).encoded()
        let listing = RecordingListing(sessions: SessionStub(context: listingSession()), adapter: PayloadAdapter(payloads: [frame]))
        let result = try await listing.refresh()
        #expect(!result.isDownloadReady)
        let entry = RecordingEntry(index: "1", originalName: "synthetic", recordedTime: "20260101000000", byteCount: 73)
        await #expect(throws: ListingFailure.incomplete) { try await listing.prepareSelection(entry) }
    }
}

@Suite struct ListingRepeatedBodyBoundaryTests {
    @Test(arguments: [32767, 32768, 32769])
    func identicalFramesStillConsumeTheRawWindowBodyBudget(size: Int) async throws {
        var duplicateBody = Data(resourceRow.utf8)
        duplicateBody += Data(repeating: 32, count: 8192 - duplicateBody.count)
        let duplicate = try Frame(command: 0x43, body: duplicateBody).encoded()
        var frames = [duplicate, duplicate]
        var remaining = size - 16384
        while remaining > 0 {
            let count = min(8192, remaining)
            frames.append(try Frame(command: 0x43, body: Data(repeating: 32, count: count)).encoded())
            remaining -= count
        }
        #expect(frames.count <= 5)
        let result = try await checkPayloads(frames)
        #expect(result.isDownloadReady == (size <= 32768))
        if size <= 32768 { #expect(result.snapshot.entries.count == 1) }
        else { #expect(result.failure == .protocolFailure(.invalidList)) }
    }
}
