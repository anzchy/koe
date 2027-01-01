#if os(macOS)
import Foundation
import Testing
import KoeDownload
import KoeTransport
@testable import KoeStore

// In-memory card: the TCP path itself is covered in KoeKitTests. Here the point
// is that Wi-Fi input goes through the SAME managed registration as Bluetooth.
private struct WiFiMemoryNetwork: WiFiByteConnecting {
    let wire: Data
    func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream { WiFiMemoryStream(wire) }
}
private actor WiFiMemoryStream: WiFiByteStream {
    private var rest: Data
    init(_ wire: Data) { rest = wire }
    func send(_ bytes: Data) {}
    func receive(upTo maximum: Int) -> Data? {
        guard !rest.isEmpty else { return nil }
        let part = Data(rest.prefix(maximum)); rest = Data(rest.dropFirst(maximum)); return part
    }
    func close() { rest = Data() }
}
private actor WiFiMemoryHotspot: HotspotLink {
    private let pair = AsyncThrowingStream<HotspotReply, Error>.makeStream()
    func replies() -> AsyncThrowingStream<HotspotReply, Error> { pair.stream }
    func write(command: UInt16, body: Data, submission: UUID) -> SendOutcome {
        pair.continuation.yield(HotspotReply(submission: submission, isOn: body == Data([1]))); return .sent
    }
}
private func wifiStoreWire(_ bytes: Data) -> Data {
    func frame(_ type: UInt32, _ body: Data) -> Data {
        Data(repeating: 0xfc, count: 4) + pr46U32(type) + pr46U32(UInt32(body.count)) + pr46U32(0) + body
    }
    return frame(2, pr46U32(UInt32(bytes.count))) + frame(3, bytes) + frame(5, Data())
}

@Suite(.storeExecutor) struct WiFiRegistrationTests {
    @Test(arguments: [true, false])
    func onlyACompleteWiFiFileIsRegistered(complete: Bool) async throws {
        let fixture = try await PR46Fixture.make(count: 1)
        let wire = wifiStoreWire(fixture.bytes), hotspot = HotspotController(link: WiFiMemoryHotspot())
        let source = WiFiDownloadSource(
            verifier: DownloadSelectionVerifier(sessions: fixture.sessions, lists: fixture.listing, baseline: fixture.choices[0].userSnapshot),
            hotspot: hotspot, hotspotSession: fixture.sessions.context,
            network: WiFiMemoryNetwork(wire: complete ? wire : Data(wire.dropLast(20))),
            endpoint: { try WiFiEndpoint(address: "127.0.0.1", port: 9) })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), managedPolicy: fixture.policy())
        do {
            let request = fixture.request()
            #expect(await source.approve([request]) == .unchanged)
            let run = await hotspot.run {
                let id = try await queue.enqueue(request), stream = await queue.events(for: id)
                try await queue.start()
                return try await pr46Report(stream)
            }
            let report = try run.result.get()
            #expect(run.closure == .closed)
            let files = try FileManager.default.contentsOfDirectory(atPath: fixture.audio.path)
            if complete {
                #expect(report.registration?.state == .registered)
                guard case .saved(let copy) = report.download else { throw PR46SetupFailure.incompleteControl }
                #expect(try Data(contentsOf: copy.location) == fixture.bytes)
                #expect(files == [copy.location.lastPathComponent])
            } else {
                #expect(report.download == .failed(.invalidContent))
                #expect(report.registration?.state != .registered)
                #expect(files.isEmpty)
            }
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }

    // Libraries accept a closed set of issue codes. The new reason must not reach them,
    // or the final history write would fail and change what is stored.
    @Test func aReplyThatIsNotTheCardsIsStoredUnderTheExistingCode() async throws {
        let fixture = try await PR46Fixture.make(count: 1), stable = ItemID(), batch = BatchID()
        let store = TaskJournalStore(library: fixture.library)
        let journal = TaskJournalDownloadJournal(store: store, batchID: batch)
        let hotspot = HotspotController(link: WiFiMemoryHotspot())
        let source = WiFiDownloadSource(
            verifier: DownloadSelectionVerifier(sessions: fixture.sessions, lists: fixture.listing, baseline: fixture.choices[0].userSnapshot),
            hotspot: hotspot, hotspotSession: fixture.sessions.context,
            network: WiFiMemoryNetwork(wire: Data("HTTP/1.1 400 Bad Request".utf8)),
            endpoint: { try WiFiEndpoint(address: "127.0.0.1", port: 9) })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: fixture.audio), clock: PR46Clock(), lifecycleJournal: journal)
        do {
            let request = fixture.request()
            let id = try await queue.enqueue(request)
            try await journal.approve([try await c4DurableApproval(queue, fixture: fixture, stable: stable)])
            #expect(await source.approve([request]) == .unchanged)
            let run = await hotspot.run {
                let stream = await queue.events(for: id)
                try await queue.start()
                return try await pr46Report(stream)
            }
            #expect(try run.result.get().download == .failed(.invalidContent))
            #expect(await queue.failureHistory(for: id) == [.unexpectedReply])
            let item = try #require(try await store.history(for: batch)?.items.first)
            let last = try #require(item.attempts.first?.checkpoints.last)
            #expect(last.phase == .settled)
            #expect(last.issue == .invalidTransfer)
            await queue.shutdown(); await fixture.cleanup()
        } catch { await queue.shutdown(); await fixture.cleanup(); throw error }
    }
}
#endif
