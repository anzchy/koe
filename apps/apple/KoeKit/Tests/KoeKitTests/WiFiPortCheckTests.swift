import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload
import KoeTestSupport

private actor PortStream: WiFiByteStream {
    private var sends = 0
    private var closes = 0
    func send(_ bytes: Data) { sends += 1 }
    func receive(upTo maximum: Int) throws -> Data? { throw CancellationError() }
    func close() { closes += 1 }
    func counts() -> [Int] { [sends, closes] }
}
// Connects, or fails as told, after an optional stop that the test releases.
private actor PortNetwork: WiFiByteConnecting {
    let stream = PortStream()
    private let failure: (any Error)?
    private var held: Bool
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var connects = 0
    init(failure: (any Error)? = nil, held: Bool = false) { self.failure = failure; self.held = held }
    func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream {
        connects += 1
        if held {
            // Cancelling also ends the stop, so a broken rule fails the test instead of hanging it.
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append($0) }
            } onCancel: { Task { await self.release() } }
        }
        if let failure { throw failure }
        return stream
    }
    func release() { held = false; let all = waiting; waiting.removeAll(); for one in all { one.resume() } }
}
private struct PortCard {
    let request: DownloadRequest
    let hotspot: HotspotController
    let link = HotspotLinkStub()
    let source: WiFiDownloadSource
    init(_ network: any WiFiByteConnecting, endpoint: WiFiEndpoint? = nil) throws {
        let request = downloadRequest()
        let list = ListSnapshot(session: request.session, independentCount: 1, entries: [request.entry], coveredRanges: [1...1], completeness: .complete)
        let hotspot = HotspotController(link: link, timing: steadyHotspot)
        let address = try endpoint ?? WiFiEndpoint(address: "127.0.0.1", port: 9)
        self.request = request; self.hotspot = hotspot
        source = WiFiDownloadSource(
            verifier: DownloadSelectionVerifier(sessions: SessionStub(context: request.session), lists: ListStub(snapshot: list), baseline: list),
            hotspot: hotspot, hotspotSession: request.session, network: network, endpoint: { address })
    }
    func ready() async throws {
        #expect(await source.approve([request]) == .unchanged)
        try await hotspot.open()
    }
}
private final class Confirmations: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ request: DownloadRequest) { lock.withLock { values.append(request.entry.originalName) } }
    var names: [String] { lock.withLock { values } }
}

@Suite(.ownThreads) struct WiFiPortCheckTests {
    @Test func aRealCheckSendsNothingAndLeavesNoConnection() async throws {
        let server = try LocalCardServer { _ in [.hold] }, endpoint = try await server.start()
        let card = try PortCard(loopbackNetwork, endpoint: endpoint)
        try await card.ready()
        #expect(await card.source.checkPort() == .reachable)
        try await downloadEventually { await server.incompleteTraffic().ended == 1 }
        let traffic = await server.incompleteTraffic()
        #expect(traffic.connections == 1 && traffic.bytes.isEmpty)
        #expect(await server.receivedRequests().isEmpty)
        #expect(await card.hotspot.close() == .closed)
        server.stop()
    }

    @Test func theConnectionIsClosedBeforeTheResult() async throws {
        let network = PortNetwork(), card = try PortCard(network)
        try await card.ready()
        #expect(await card.source.checkPort() == .reachable)
        #expect(await network.stream.counts() == [0, 1])
    }

    @Test func everyFailureKeepsItsOwnReason() async throws {
        let cases: [(any Error, WiFiPortCheck)] = [
            (WiFiTransferFailure.connectionRefused, .refused),
            (WiFiTransferFailure.timedOut, .timedOut),
            (WiFiTransferFailure.localNetworkDenied, .localNetworkDenied),
            (WiFiTransferFailure.wifiUnavailable, .wifiUnavailable),
            (WiFiTransferFailure.connectionFailed, .unknown),
            (CancellationError(), .cancelled)
        ]
        for (error, expected) in cases {
            let card = try PortCard(PortNetwork(failure: error))
            try await card.ready()
            #expect(await card.source.checkPort() == expected)
        }
    }

    @Test func noConnectionWithoutApprovalOrAnOpenHotspot() async throws {
        let network = PortNetwork(), card = try PortCard(network)
        #expect(await card.source.checkPort() == .reselectRequired)
        #expect(await card.source.approve([card.request]) == .unchanged)
        #expect(await card.source.checkPort() == .hotspotNotOpen)
        try await card.hotspot.open()
        #expect(await card.hotspot.close() == .closed)
        #expect(await card.source.checkPort() == .hotspotNotOpen)
        #expect(await network.connects == 0)
    }

    @Test func aHotspotLostDuringTheCheckIsNotReachable() async throws {
        let network = PortNetwork(held: true), card = try PortCard(network), hotspot = card.hotspot
        try await card.ready()
        let source = card.source, check = Task { await source.checkPort() }
        try await downloadEventually { await network.connects == 1 }
        await card.link.disconnect()
        try await downloadEventually { await !hotspot.isOpen }
        await network.release()
        #expect(await check.value == .hotspotNotOpen)
        #expect(await network.stream.counts() == [0, 1])
    }

    @Test func aCancelledCheckClosesAndReportsCancelled() async throws {
        let network = PortNetwork(held: true), card = try PortCard(network)
        try await card.ready()
        let source = card.source, check = Task { await source.checkPort() }
        try await downloadEventually { await network.connects == 1 }
        check.cancel()
        await network.release() // this network connects although the check was cancelled
        #expect(await check.value == .cancelled)
        #expect(await network.stream.counts() == [0, 1])
    }

    @Test func checkAndDownloadExcludeEachOtherWithoutUsingTheAttempt() async throws {
        let network = PortNetwork(held: true), card = try PortCard(network)
        try await card.ready()
        let source = card.source, attempt = UUID(), check = Task { await source.checkPort() }
        try await downloadEventually { await network.connects == 1 }
        #expect(await source.checkPort() == .busy)
        await #expect(throws: DownloadIssue.busy) { _ = try await downloadBounded { try await source.begin(card.request, attempt: attempt) } }
        await network.release()
        #expect(await check.value == .reachable)
        // Same approval, same attempt number: the check used neither.
        #expect(await source.verify(card.request) == .unchanged)
        _ = try await source.begin(card.request, attempt: attempt)
        #expect(await source.checkPort() == .busy)
        await source.end(attempt: attempt)
        #expect(await source.checkPort() == .reachable)
        #expect(await network.connects == 3)
    }

    @Test func theCardIsConfirmedOncePerFileByItsRealReply() async throws {
        let bytes = try DownloadSyntheticOgg.exactSize(20_000), seen = Confirmations()
        let bench = try await WiFiBench.make([("one", 20_000), ("two", 20_000)], onCardConfirmed: { seen.add($0) }) { _ in [.send(wifiWire(bytes)), .finish] }
        #expect(await bench.source.approve(bench.requests) == .unchanged)
        #expect(seen.names.isEmpty)
        let run = try await bench.downloadAll()
        #expect(try run.result.get().count == 2)
        #expect(seen.names == ["one", "two"])
        #expect(await bench.server.receivedRequests().count == 2) // no extra request
        await bench.finish()
    }

    // The fact stays true when later data is bad, even in the same read.
    enum Reply: CaseIterable, Sendable { case web, wrongSize, dataFirst, closed, goodThenBroken }
    @Test(arguments: Reply.allCases)
    func onlyAMatchingFirstReplyConfirmsTheCard(reply: Reply) async throws {
        let seen = Confirmations()
        let bench = try await WiFiBench.make([("synthetic", 9_000)], onCardConfirmed: { seen.add($0) }) { _ in
            switch reply {
            case .web: return [.send(Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8)), .finish]
            case .wrongSize: return [.send(wifiFrame(2, wifiWord(9_001))), .hold]
            case .dataFirst: return [.send(wifiFrame(3, Data([1]))), .hold]
            case .closed: return [.finish]
            case .goodThenBroken: return [.send(wifiFrame(2, wifiWord(9_000)) + Data(repeating: 0, count: 16)), .hold]
            }
        }
        let run = try await bench.downloadAll()
        #expect(try run.result.get().first?.download == .failed(.invalidContent))
        let id = await bench.queue.snapshot().items[0].id
        let issues = await bench.queue.failureHistory(for: id)
        switch reply {
        case .web, .dataFirst, .goodThenBroken: #expect(issues == [.unexpectedReply])
        case .wrongSize: #expect(issues == [.invalidSize])
        case .closed: #expect(issues == [.missingCompletion])
        }
        #expect(seen.names == (reply == .goodThenBroken ? ["synthetic"] : []))
        #expect(try bench.storedFiles().isEmpty)
        await bench.finish()
    }
}
