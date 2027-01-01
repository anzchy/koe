import Foundation
import CryptoKit
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
import KoeTestSupport

private func savedCopy(_ report: DownloadReport?) -> LocalCopy? {
    if case .saved(let copy)? = report?.download { return copy }
    return nil
}

@Suite(.ownThreads) struct WiFiDownloadTests {
    @Test func wifiAndBluetoothSaveTheSameBytesAndDigest() async throws {
        let bytes = try DownloadSyntheticOgg.exactSize(200_000)
        let wifi = try await WiFiBench.make([("synthetic", bytes.count)]) { _ in [.send(wifiWire(bytes)), .hold] }
        let run = try await wifi.downloadAll()
        #expect(run.closure == .closed)
        let wifiReports = try run.result.get()
        let wifiCopy = try #require(savedCopy(wifiReports.first))

        let root = downloadPrivateRoot(), source = DownloadScriptedSource()
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: root))
        let id = try await queue.enqueue(wifi.requests[0])
        try await queue.start()
        let attempt = try #require(await source.attempts().first)
        await source.send(try bluetoothWire(bytes), on: attempt)
        await source.finish(on: attempt)
        try await downloadEventually { await queue.report(for: id) != nil }
        let bluetoothReport = await queue.report(for: id)
        let bluetoothCopy = try #require(savedCopy(bluetoothReport))

        #expect(try Data(contentsOf: wifiCopy.location) == bytes)
        #expect(try Data(contentsOf: bluetoothCopy.location) == bytes)
        #expect(wifiCopy.contentDigest == bluetoothCopy.contentDigest)
        #expect(wifiCopy.contentDigest == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(wifiCopy.byteCount == bluetoothCopy.byteCount)
        #expect(await wifi.server.receivedRequests() == [wifiFrame(1, Data("synthetic".utf8))])
        await queue.shutdown(); try? FileManager.default.removeItem(at: root)
        await wifi.finish()
    }

    @Test func batchUsesOneConnectionPerFileAndOneHotspot() async throws {
        let first = try DownloadSyntheticOgg.exactSize(20_000), second = try DownloadSyntheticOgg.exactSize(9_000)
        let bench = try await WiFiBench.make([("one", 20_000), ("two", 9_000)]) { name in [.send(wifiWire(name == "one" ? first : second)), .finish] }
        let run = try await bench.downloadAll(), reports = try run.result.get()
        #expect(reports.count == 2)
        for (report, bytes) in zip(reports, [first, second]) {
            let copy = try #require(savedCopy(report))
            #expect(try Data(contentsOf: copy.location) == bytes)
        }
        #expect(await bench.server.receivedRequests().count == 2)
        #expect(await bench.link.bodies() == [Data([1]), Data([0])])
        await bench.finish()
    }

    // Every damaged transfer ends as a failure, leaves no file, and still closes the hotspot.
    enum Damage: String, CaseIterable, Sendable {
        case cutMidway, resetMidway, missingDone, earlyDone, extraBlock, extraAfterDone, extraByteLater
        case otherFileSize, missingFile, reorderedBlocks, flippedByte, notOgg, badMagic, bluetoothFrame
    }
    @Test(arguments: Damage.allCases)
    func damagedTransferIsNeverStored(damage: Damage) async throws {
        let good = try DownloadSyntheticOgg.exactSize(40_000), blocks = wifiBlocks(good)
        let size = wifiFrame(2, wifiWord(UInt32(good.count))), done = wifiFrame(5)
        let body = blocks.reduce(Data()) { $0 + wifiFrame(3, $1) }
        let other = try DownloadSyntheticOgg.exactSize(30_000)
        let bluetooth = try bluetoothWire(good)
        let bench = try await WiFiBench.make([("synthetic", good.count)]) { _ in
            switch damage {
            case .cutMidway: return [.send(size + body.prefix(20_000)), .finish]
            case .resetMidway: return [.send(size + body.prefix(20_000)), .reset]
            case .missingDone: return [.send(size + body), .finish]
            case .earlyDone: return [.send(size + wifiFrame(3, blocks[0]) + done), .hold]
            case .extraBlock: return [.send(size + body + wifiFrame(3, Data([1])) + done), .hold]
            case .extraAfterDone: return [.send(wifiWire(good) + wifiFrame(3, Data([1]))), .hold]
            case .extraByteLater: return [.send(wifiWire(good)), .send(Data([0])), .hold]
            case .otherFileSize: return [.send(wifiWire(other)), .hold]
            case .missingFile: return [.send(wifiFrame(2, wifiWord(0)) + done), .hold]
            case .reorderedBlocks:
                let swapped = [blocks[1], blocks[0]] + blocks.dropFirst(2)
                return [.send(size + swapped.reduce(Data()) { $0 + wifiFrame(3, $1) } + done), .hold]
            case .flippedByte:
                var bad = good; bad[20_000] ^= 1
                return [.send(wifiWire(bad)), .hold]
            case .notOgg: return [.send(wifiWire(Data(repeating: 65, count: good.count))), .hold]
            case .badMagic: return [.send(Data(repeating: 0, count: 64)), .hold]
            case .bluetoothFrame: return [.send(bluetooth), .hold]
            }
        }
        let run = try await bench.downloadAll()
        let reports = try run.result.get()
        guard case .failed(let failure)? = reports.first?.download else {
            Issue.record("damaged transfer was accepted: \(damage.rawValue)"); await bench.finish(); return
        }
        #expect(failure == .invalidContent)
        #expect(try bench.storedFiles().isEmpty)
        #expect(run.closure == .closed)
        let id = await bench.queue.snapshot().items[0].id
        let issue = await bench.queue.failureHistory(for: id)
        switch damage {
        case .cutMidway, .missingDone, .earlyDone: #expect(issue == [.missingCompletion])
        case .otherFileSize, .missingFile: #expect(issue == [.invalidSize])
        case .reorderedBlocks, .flippedByte, .notOgg: #expect(issue == [.invalidOgg])
        case .resetMidway: #expect(issue.count == 1)
        case .badMagic, .bluetoothFrame: #expect(issue == [.unexpectedReply])
        default: #expect(issue == [.invalidTransfer])
        }
        await bench.finish()
    }

    @Test func silentCardStallsInsteadOfWaitingForever() async throws {
        let good = try DownloadSyntheticOgg.exactSize(40_000), clock = DownloadManualClock()
        let bench = try await WiFiBench.make([("synthetic", good.count)], clock: clock) { _ in [.send(Data(wifiWire(good).prefix(20_000))), .hold] }
        #expect(await bench.source.approve(bench.requests) == .unchanged)
        try await bench.hotspot.open()
        let id = try await bench.queue.enqueue(bench.requests[0])
        let progress = await bench.queue.events(for: id)
        try await bench.queue.start()
        // Both complete blocks have arrived; the third stays partial forever.
        try await downloadBounded { for try await event in progress { if case .effectiveBytes(16_384, _) = event { return } } }
        try await clock.advance(to: .seconds(11))
        await bench.queue.checkDeadline()
        #expect(await bench.queue.failureHistory(for: id) == [.stalled])
        #expect(try bench.storedFiles().isEmpty)
        #expect(await bench.hotspot.close() == .closed)
        await bench.finish()
    }

    @Test func cancelledAttemptCannotTouchTheNextFile() async throws {
        let old = try DownloadSyntheticOgg.exactSize(40_000), next = try DownloadSyntheticOgg.exactSize(9_000)
        let bench = try await WiFiBench.make([("old", old.count), ("next", next.count)]) { name in
            name == "old" ? [.send(Data(wifiWire(old).prefix(20_000))), .hold] : [.send(wifiWire(next)), .hold]
        }
        #expect(await bench.source.approve(bench.requests) == .unchanged)
        try await bench.hotspot.open()
        let first = try await bench.queue.enqueue(bench.requests[0])
        let progress = await bench.queue.events(for: first)
        try await bench.queue.start()
        try await downloadBounded { for try await event in progress { if case .effectiveBytes = event { return } } }
        await bench.queue.cancelItem(first)
        #expect(await bench.queue.report(for: first)?.download == .cancelled)
        #expect(try bench.storedFiles().isEmpty)
        // The card keeps talking on the old connection while the next file runs.
        await bench.server.sendLate(Data(wifiWire(old).dropFirst(20_000)), connection: 0)
        let second = try await bench.queue.enqueue(bench.requests[1])
        try await bench.queue.start()
        try await downloadEventually { await bench.queue.report(for: second) != nil }
        let report = await bench.queue.report(for: second)
        let copy = try #require(savedCopy(report))
        #expect(try Data(contentsOf: copy.location) == next)
        #expect(try bench.storedFiles().count == 1)
        #expect(await bench.hotspot.close() == .closed)
        await bench.finish()
    }

    @Test func noFileIsRequestedWithoutApprovalOrAnOpenHotspot() async throws {
        let bench = try await WiFiBench.make([("synthetic", 9_000)]) { _ in [.hold] }
        let request = bench.requests[0]
        #expect(await bench.source.verify(request) == .changed)
        await #expect(throws: DownloadIssue.reselectRequired) { try await bench.source.begin(request, attempt: UUID()) }
        #expect(await bench.source.approve(bench.requests) == .unchanged)
        #expect(await bench.source.verify(request) == .unknown) // hotspot still closed
        await #expect(throws: DownloadIssue.sendUnconfirmed) { try await bench.source.begin(request, attempt: UUID()) }
        try await bench.hotspot.open()
        #expect(await bench.source.verify(request) == .unchanged)
        let unlisted = DownloadRequest(session: request.session, entry: RecordingEntry(index: "2", originalName: "unlisted",
            recordedTime: "20260101000000", byteCount: 9_000), candidate: .none)
        #expect(await bench.source.verify(unlisted) == .changed)
        #expect(await bench.source.approve([request, unlisted]) == .changed) // and the old approval is gone
        #expect(await bench.source.verify(request) == .changed)
        #expect(await bench.server.receivedRequests().isEmpty)
        #expect(await bench.hotspot.close() == .closed)
        await bench.finish()
    }

    @Test func hotspotOfAnotherCardIsRefused() async throws {
        let request = downloadRequest()
        let list = ListSnapshot(session: request.session, independentCount: 1, entries: [request.entry], coveredRanges: [1...1], completeness: .complete)
        let other = SessionContext(generation: UUID(), identity: .verifiedSerial("other-card"), firmware: request.session.firmware)
        let source = WiFiDownloadSource(
            verifier: DownloadSelectionVerifier(sessions: SessionStub(context: request.session), lists: ListStub(snapshot: list), baseline: list),
            hotspot: HotspotController(link: HotspotLinkStub()), hotspotSession: other, network: loopbackNetwork,
            endpoint: { throw WiFiTransferFailure.invalidEndpoint })
        #expect(await source.approve([request]) == .changed)
    }

    @Test func attemptsAreSingleUseAndOneAtATime() async throws {
        let bench = try await WiFiBench.make([("synthetic", 9_000)]) { _ in [.hold] }
        #expect(await bench.source.approve(bench.requests) == .unchanged)
        try await bench.hotspot.open()
        let attempt = UUID()
        _ = try await bench.source.begin(bench.requests[0], attempt: attempt)
        await #expect(throws: DownloadIssue.busy) { try await bench.source.begin(bench.requests[0], attempt: UUID()) }
        await bench.source.end(attempt: UUID()) // not its owner
        await #expect(throws: DownloadIssue.busy) { try await bench.source.begin(bench.requests[0], attempt: UUID()) }
        await bench.source.end(attempt: attempt)
        await #expect(throws: DownloadIssue.staleAttempt) { try await bench.source.begin(bench.requests[0], attempt: attempt) }
        #expect(await bench.hotspot.close() == .closed)
        await bench.finish()
    }

    @Test func savedFileAndUnknownHotspotAreReportedSeparately() async throws {
        let bytes = try DownloadSyntheticOgg.exactSize(9_000)
        let bench = try await WiFiBench.make([("synthetic", bytes.count)], steps: [.reply(true), .silent, .silent], timing: quickHotspot) { _ in [.send(wifiWire(bytes)), .finish] }
        let run = try await bench.downloadAll()
        let reports = try run.result.get()
        #expect(savedCopy(reports.first) != nil)
        #expect(run.closure == .unknown(.noReply))
        await bench.finish()
    }

    @Test func connectorReportsRefusalAndStopsOnCancellation() async throws {
        let server = try LocalCardServer { _ in [.hold] }
        let endpoint = try await server.start()
        let stream = try await loopbackNetwork.connect(to: endpoint, timeout: .seconds(3))
        let reading = Task { try await stream.receive(upTo: 16) }
        try await ContinuousClock().sleep(for: .milliseconds(50))
        reading.cancel()
        await #expect(throws: (any Error).self) { try await downloadBounded { try await reading.value } }
        await stream.close(); await stream.close()
        server.stop()
        let closed = try WiFiEndpoint(address: "127.0.0.1", port: 1) // nothing listens here
        await #expect(throws: WiFiTransferFailure.connectionRefused) { try await loopbackNetwork.connect(to: closed, timeout: .seconds(1)) }
    }
}
