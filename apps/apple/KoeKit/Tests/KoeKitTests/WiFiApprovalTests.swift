import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
import KoeTestSupport

// Delivers its script, then keeps the last read pending until it is closed here.
private actor WiFiHeldStream: WiFiByteStream {
    private var chunks: [Data]
    private var pending: CheckedContinuation<Data?, any Error>?
    private var closed = false
    private var sent: [Data] = []
    private let waiting = AsyncStream<Void>.makeStream()
    init(_ chunks: [Data] = []) { self.chunks = chunks }
    func send(_ bytes: Data) { sent.append(bytes) }
    func receive(upTo maximum: Int) async throws -> Data? {
        if !chunks.isEmpty { return chunks.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            if closed { continuation.resume(throwing: CancellationError()) }
            else { pending = continuation; waiting.continuation.yield(()) }
        }
    }
    func close() { closed = true; let read = pending; pending = nil; read?.resume(throwing: CancellationError()) }
    func sentBytes() -> [Data] { sent }
    nonisolated func untilReading() async { for await _ in waiting.stream { break } }
}
private struct WiFiHeldNetwork: WiFiByteConnecting {
    let stream: WiFiHeldStream
    var beforeReturning: @Sendable () async -> Void = {}
    func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream { await beforeReturning(); return stream }
}
private struct WiFiApprovalCard {
    let request: DownloadRequest
    let list: ListSnapshot
    let link = HotspotLinkStub()
    let hotspot: HotspotController
    init(size: Int = 9_000) {
        let session = downloadRequest().session
        let entry = RecordingEntry(index: "1", originalName: "synthetic", recordedTime: "20260101000000", byteCount: UInt64(size))
        request = DownloadRequest(session: session, entry: entry, candidate: .none)
        list = ListSnapshot(session: session, independentCount: 1, entries: [entry], coveredRanges: [1...1], completeness: .complete)
        hotspot = HotspotController(link: link, timing: steadyHotspot)
    }
    func source(_ network: any WiFiByteConnecting, timing: WiFiDownloadTiming = WiFiDownloadTiming(),
                hotspotSession: SessionContext? = nil) -> WiFiDownloadSource {
        WiFiDownloadSource(verifier: DownloadSelectionVerifier(sessions: SessionStub(context: request.session), lists: ListStub(snapshot: list), baseline: list),
                           hotspot: hotspot, hotspotSession: hotspotSession ?? request.session, network: network,
                           endpoint: { try WiFiEndpoint(address: "127.0.0.1", port: 9) }, timing: timing)
    }
}

private func isApproved(_ source: WiFiDownloadSource) async -> Bool { await source.approvedBatch != nil }

@Suite(.ownThreads) struct WiFiApprovalTests {
    @Test func approvalIsIssuedOnlyByASuccessfulCheckAndCoversOnlyItsOwnList() async throws {
        let card = WiFiApprovalCard(), source = card.source(WiFiHeldNetwork(stream: WiFiHeldStream()))
        #expect(await !isApproved(source))
        let unlisted = DownloadRequest(session: card.request.session, entry: RecordingEntry(index: "2", originalName: "unlisted",
            recordedTime: "20260101000000", byteCount: 9_000), candidate: .none)
        #expect(await source.approve([unlisted]) == .changed)
        #expect(await !isApproved(source))
        #expect(await source.approve([card.request]) == .unchanged)
        let approval = try #require(await source.approvedBatch)
        #expect(await approval.confirm(card.request, listedIn: card.list) == .unknown) // hotspot not open yet
        try await card.hotspot.open()
        #expect(await approval.confirm(card.request, listedIn: card.list) == .unchanged)
        #expect(await approval.confirm(unlisted, listedIn: card.list) == .changed)
        let otherList = ListSnapshot(session: card.request.session, independentCount: 2, entries: [card.request.entry, unlisted.entry],
                                     coveredRanges: [1...2], completeness: .complete)
        #expect(await approval.confirm(card.request, listedIn: otherList) == .changed)
        #expect(await card.hotspot.close() == .closed)
        #expect(await approval.confirm(card.request, listedIn: card.list) == .unknown)
    }

    // The same card and firmware, but connected again: the list was checked in another session.
    @Test func aHotspotOfAnotherConnectionToTheSameCardIsNotApproved() async throws {
        let card = WiFiApprovalCard(), session = card.request.session
        let other = SessionContext(generation: UUID(), identity: session.identity, firmware: session.firmware)
        let source = card.source(WiFiHeldNetwork(stream: WiFiHeldStream()), hotspotSession: other)
        #expect(await source.approve([card.request]) == .changed)
        #expect(await !isApproved(source))
        #expect(await card.link.captured().isEmpty)
    }

    @Test func aNewerCheckReplacesTheOldApprovalEvenWhenItFails() async throws {
        let card = WiFiApprovalCard(), source = card.source(WiFiHeldNetwork(stream: WiFiHeldStream()))
        #expect(await source.approve([card.request]) == .unchanged)
        let first = try #require(await source.approvedBatch)
        #expect(await source.approve([card.request]) == .unchanged)
        let second = try #require(await source.approvedBatch)
        try await card.hotspot.open()
        #expect(await first.confirm(card.request, listedIn: card.list) == .changed)
        #expect(await second.confirm(card.request, listedIn: card.list) == .unchanged)
        #expect(await source.approve([]) == .unknown)
        #expect(await second.confirm(card.request, listedIn: card.list) == .changed)
        #expect(await card.hotspot.close() == .closed)
    }

    // The list stub still answers here, so only the ordering rule can refuse.
    @Test func aCheckThatDidNotFinishBeforeOpeningIsNoApproval() async throws {
        let card = WiFiApprovalCard(), source = card.source(WiFiHeldNetwork(stream: WiFiHeldStream()))
        try await card.hotspot.open()
        #expect(await source.approve([card.request]) == .unknown)
        #expect(await !isApproved(source))
        #expect(await source.verify(card.request) == .changed)
        #expect(await card.hotspot.close() == .closed)
    }

    @Test func approvalExpiresWhenTheHotspotIsOpenedTooLate() async throws {
        let card = WiFiApprovalCard(), stream = WiFiHeldStream()
        let source = card.source(WiFiHeldNetwork(stream: stream), timing: WiFiDownloadTiming(approvalLifetime: .milliseconds(1)))
        #expect(await source.approve([card.request]) == .unchanged)
        let approval = try #require(await source.approvedBatch)
        try await ContinuousClock().sleep(for: .milliseconds(20))
        try await card.hotspot.open()
        #expect(await approval.confirm(card.request, listedIn: card.list) == .changed)
        #expect(await source.verify(card.request) == .changed)
        await #expect(throws: DownloadIssue.reselectRequired) { try await source.begin(card.request, attempt: UUID()) }
        #expect(await stream.sentBytes().isEmpty)
        #expect(await card.hotspot.close() == .closed)
    }

    @Test func hotspotLostWhileConnectingSendsNoFileRequest() async throws {
        let card = WiFiApprovalCard(), stream = WiFiHeldStream(), hotspot = card.hotspot, link = card.link
        let source = card.source(WiFiHeldNetwork(stream: stream, beforeReturning: {
            await link.disconnect()
            while await hotspot.isOpen { await Task.yield() }
        }))
        #expect(await source.approve([card.request]) == .unchanged)
        try await hotspot.open()
        await #expect(throws: DownloadIssue.sendUnconfirmed) { try await source.begin(card.request, attempt: UUID()) }
        #expect(await stream.sentBytes().isEmpty)
        #expect(await hotspot.close() == .unknown(.connectionLost))
    }

    // All bytes and "done" arrived, but the socket was closed here during the
    // silence check. That is not proof that nothing followed.
    @Test func stoppingDuringTheFinalSilenceIsNotACompletedWindow() async throws {
        let bytes = try DownloadSyntheticOgg.exactSize(9_000), card = WiFiApprovalCard(size: 9_000)
        let stream = WiFiHeldStream([wifiWire(bytes)])
        let source = card.source(WiFiHeldNetwork(stream: stream), timing: WiFiDownloadTiming(trailingQuiet: .seconds(30)))
        #expect(await source.approve([card.request]) == .unchanged)
        try await card.hotspot.open()
        let attempt = UUID(), start = try await source.begin(card.request, attempt: attempt)
        let reading = Task { () async throws -> Bool in
            for try await event in start.input { if case .windowEnded = event { return true } }
            return false
        }
        try await downloadBounded { await stream.untilReading() }
        await source.end(attempt: attempt)
        await #expect(throws: DownloadIssue.cancelled) { try await downloadBounded { try await reading.value } }
        #expect(await card.hotspot.close() == .closed)
    }

    @Test(arguments: [true, false])
    func localStopIsNeverThePeersOrderlyEnd(byCancelling: Bool) async throws {
        let server = try LocalCardServer { name in name == "ends" ? [.finish] : [.hold] }
        let endpoint = try await server.start()
        let held = try await loopbackNetwork.connect(to: endpoint, timeout: .seconds(3))
        let reading = Task { try await held.receive(upTo: 16) }
        try await ContinuousClock().sleep(for: .milliseconds(50))
        if byCancelling { reading.cancel() } else { await held.close() }
        await #expect(throws: CancellationError.self) { try await downloadBounded { try await reading.value } }
        await #expect(throws: CancellationError.self) { try await downloadBounded { try await held.receive(upTo: 16) } }
        await #expect(throws: CancellationError.self) { try await downloadBounded { try await held.send(Data([1])) } }
        await held.close()

        let ended = try await loopbackNetwork.connect(to: endpoint, timeout: .seconds(3))
        try await ended.send(wifiFrame(1, Data("ends".utf8)))
        #expect(try await downloadBounded { try await ended.receive(upTo: 16) } == nil)
        #expect(try await downloadBounded { try await ended.receive(upTo: 16) } == nil)
        await ended.close()
        await #expect(throws: CancellationError.self) { try await downloadBounded { try await ended.receive(upTo: 16) } }
        server.stop()
    }

    @Test func cardEndpointStillAcceptsOnlyLocalLiterals() throws {
        #expect(throws: WiFiTransferFailure.invalidEndpoint) { try WiFiEndpoint(cardAddress: "8.8.8.8") }
        #expect(throws: WiFiTransferFailure.invalidEndpoint) { try WiFiEndpoint(cardAddress: "card.local") }
        #expect("\(try WiFiEndpoint(cardAddress: "127.0.0.1"))" == "<redacted Wi-Fi endpoint>")
    }
}
