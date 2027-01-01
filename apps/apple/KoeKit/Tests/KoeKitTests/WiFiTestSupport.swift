import Foundation
import Network
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport
@testable import KoeTransport

func wifiWord(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
// Written independently of the production encoder/decoder.
func wifiFrame(_ type: UInt32, _ body: Data = Data(), length: UInt32? = nil, argument: UInt32 = 0) -> Data {
    Data([0xfc, 0xfc, 0xfc, 0xfc]) + wifiWord(type) + wifiWord(length ?? UInt32(body.count)) + wifiWord(argument) + body
}
func wifiBlocks(_ bytes: Data) -> [Data] {
    stride(from: 0, to: bytes.count, by: 8192).map { Data(bytes.dropFirst($0).prefix(8192)) }
}
func wifiWire(_ bytes: Data) -> Data {
    wifiFrame(2, wifiWord(UInt32(bytes.count))) + wifiBlocks(bytes).reduce(Data()) { $0 + wifiFrame(3, $1) } + wifiFrame(5)
}
func bluetoothWire(_ bytes: Data) throws -> Data {
    var wire = try Frame(command: 0x0245, body: wifiWord(UInt32(bytes.count))).encoded()
    var end = 0
    while end < bytes.count {
        let part = Data(bytes.dropFirst(end).prefix(472)); end += part.count
        wire += try Frame(command: 0x0345, body: wifiWord(UInt32(end)) + part).encoded()
    }
    return wire + (try Frame(command: 0x0445, body: wifiWord(UInt32(bytes.count))).encoded())
}
func wifiFile(name: String = "synthetic", size: UInt64) throws -> BluetoothDownloadRequest {
    try BluetoothDownloadRequest(generation: UUID(), attempt: UUID(), verifiedSerial: "SYNTHETIC", originalName: name, byteCount: size)
}

// Scripted card side of the hotspot commands. Each write consumes one step.
actor HotspotLinkStub: HotspotLink {
    enum Step: Sendable {
        case reply(Bool), silent, notSent, unknown, drop
        case hold // accepted, answered later by the test
        case stuck // the write itself does not return until the test ends it
    }
    struct Write: Equatable { let command: UInt16; let body: Data }
    private var steps: [Step]
    private var writes: [Write] = []
    private var submissions: [UUID] = []
    private var stuck: [Int: CheckedContinuation<SendOutcome, Never>] = [:]
    private var isReleased = false
    private let pair = AsyncThrowingStream<HotspotReply, Error>.makeStream()
    init(_ steps: [Step] = [.reply(true), .reply(false)]) { self.steps = steps }
    func replies() -> AsyncThrowingStream<HotspotReply, Error> { pair.stream }
    func write(command: UInt16, body: Data, submission: UUID) async -> SendOutcome {
        writes.append(Write(command: command, body: body)); submissions.append(submission)
        let step: Step = steps.isEmpty ? .silent : steps.removeFirst()
        switch step {
        case .reply(let value): pair.continuation.yield(HotspotReply(submission: submission, isOn: value)); return .sent
        case .silent, .hold: return .sent
        case .stuck:
            guard !isReleased else { return .sent }
            let index = writes.count - 1
            return await withCheckedContinuation { stuck[index] = $0 }
        case .notSent: return .notSent
        case .unknown: return .unknown
        case .drop: pair.continuation.finish(throwing: BluetoothFailure.disconnected); return .sent
        }
    }
    func finishWrite(_ index: Int, _ outcome: SendOutcome) { stuck.removeValue(forKey: index)?.resume(returning: outcome) }
    /// Ends every stuck write, also the coming ones.
    func releaseWrites() {
        isReleased = true
        for index in Array(stuck.keys) { finishWrite(index, .sent) }
    }
    /// Without the limit under test the run would hang. This ends the writes long after it.
    nonisolated func releasingWritesLater() -> Task<Void, Never> {
        Task {
            do { try await ContinuousClock().sleep(for: .seconds(30)) } catch { return }
            await self.releaseWrites()
        }
    }
    func captured() -> [Write] { writes }
    func bodies() -> [Data] { writes.map(\.body) }
    func submission(_ index: Int) -> UUID { submissions[index] }
    func answer(_ isOn: Bool, write index: Int) { pair.continuation.yield(HotspotReply(submission: submissions[index], isOn: isOn)) }
    func push(_ isOn: Bool) { pair.continuation.yield(HotspotReply(submission: UUID(), isOn: isOn)) }
    func disconnect() { pair.continuation.finish(throwing: BluetoothFailure.disconnected) }
}
// Only for scripts that deliberately leave a command unanswered.
let quickHotspot = HotspotTiming(open: .milliseconds(500), close: .milliseconds(500))
let steadyHotspot = HotspotTiming(open: .seconds(5), close: .seconds(5))
// Only for writes that never return. The others must return within the same limit.
let stuckHotspot = HotspotTiming(open: .seconds(5), close: .seconds(5), write: .seconds(3))

// The production connector with one change: it requires loopback instead of Wi-Fi.
let loopbackNetwork = LocalNetworkConnector(interface: .loopback)

// A real TCP card on 127.0.0.1 with a system-chosen port. It reads one request per
// connection and plays the script for that file name; nothing leaves the host.
final class LocalCardServer: @unchecked Sendable {
    enum Step: Sendable { case send(Data), finish, reset, hold }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "koe.test.card")
    private let script: @Sendable (String) -> [Step]
    private var requests: [Data] = []
    private var connections: [NWConnection] = []
    private var received = Data()
    private var ended = 0
    private var starting: CheckedContinuation<UInt16, any Error>?

    init(script: @escaping @Sendable (String) -> [Step]) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.script = script
    }
    func start() async throws -> WiFiEndpoint {
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            queue.async {
                self.starting = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self, let waiting = self.starting else { return }
                    switch state {
                    case .ready: self.starting = nil; waiting.resume(returning: self.listener.port?.rawValue ?? 0)
                    case .failed(let error): self.starting = nil; waiting.resume(throwing: error)
                    default: break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                self.listener.start(queue: self.queue)
            }
        }
        return try WiFiEndpoint(address: "127.0.0.1", port: port)
    }
    func stop() { queue.async { self.listener.cancel(); for c in self.connections { c.cancel() } } }
    func receivedRequests() async -> [Data] {
        await withCheckedContinuation { c in queue.async { c.resume(returning: self.requests) } }
    }
    // Everything connections sent before their request was complete, and how many ended.
    func incompleteTraffic() async -> (connections: Int, bytes: Data, ended: Int) {
        await withCheckedContinuation { c in queue.async { c.resume(returning: (self.connections.count, self.received, self.ended)) } }
    }
    // Writes on an already used connection, whatever the client did since.
    func sendLate(_ bytes: Data, connection index: Int) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async {
            self.connections[index].send(content: bytes, completion: .contentProcessed { _ in c.resume() })
        } }
    }
    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 16, maximumLength: 16) { [weak self] head, _, _, _ in
            guard let self else { return }
            guard let head, head.count == 16 else { self.received += head ?? Data(); self.ended += 1; return }
            let length = Int(head[head.startIndex + 8]) // test names are short
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { name, _, _, _ in
                guard let name else { return }
                self.requests.append(head + name)
                self.play(self.script(String(decoding: name, as: UTF8.self))[...], on: connection)
            }
        }
    }
    private func play(_ steps: ArraySlice<Step>, on connection: NWConnection) {
        guard let step = steps.first else { return }
        switch step {
        case .send(let bytes):
            connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                if error == nil { self?.play(steps.dropFirst(), on: connection) }
            })
        case .finish: connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        case .reset: connection.forceCancel()
        case .hold: break
        }
    }
}

// The whole core for one batch: real verifier, hotspot controller, TCP connector,
// source and queue. Only the card (Bluetooth replies and TCP server) is simulated.
struct WiFiBench {
    let requests: [DownloadRequest]
    let source: WiFiDownloadSource
    let queue: DownloadQueue
    let hotspot: HotspotController
    let link: HotspotLinkStub
    let server: LocalCardServer
    let root: URL

    static func make(_ files: [(name: String, size: Int)], steps: [HotspotLinkStub.Step] = [.reply(true), .reply(false)],
                     timing: HotspotTiming = steadyHotspot, clock: any DownloadClock = MonotonicDownloadClock(),
                     onCardConfirmed: (@Sendable (DownloadRequest) -> Void)? = nil,
                     script: @escaping @Sendable (String) -> [LocalCardServer.Step]) async throws -> WiFiBench {
        let session = downloadRequest().session
        let entries = files.enumerated().map {
            RecordingEntry(index: String($0.offset + 1), originalName: $0.element.name, recordedTime: "20260101000000", byteCount: UInt64($0.element.size))
        }
        let list = ListSnapshot(session: session, independentCount: entries.count, entries: entries, coveredRanges: [1...entries.count], completeness: .complete)
        let server = try LocalCardServer(script: script), endpoint = try await server.start()
        let link = HotspotLinkStub(steps), hotspot = HotspotController(link: link, timing: timing)
        let source = WiFiDownloadSource(
            verifier: DownloadSelectionVerifier(sessions: SessionStub(context: session), lists: ListStub(snapshot: list), baseline: list),
            hotspot: hotspot, hotspotSession: session, network: loopbackNetwork, endpoint: { endpoint },
            timing: WiFiDownloadTiming(connect: .seconds(3), trailingQuiet: .milliseconds(100)), onCardConfirmed: onCardConfirmed)
        let root = downloadPrivateRoot()
        return WiFiBench(requests: entries.map { DownloadRequest(session: session, entry: $0, candidate: .none) }, source: source,
                         queue: DownloadQueue(source: source, directory: try DownloadDirectory(root: root), clock: clock),
                         hotspot: hotspot, link: link, server: server, root: root)
    }
    func finish() async {
        await queue.shutdown()
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }
    func storedFiles() throws -> [String] {
        FileManager.default.fileExists(atPath: root.path) ? try FileManager.default.contentsOfDirectory(atPath: root.path) : []
    }
    // Runs every selected file in order and returns the reports with the closing result.
    func downloadAll() async throws -> HotspotRun<[DownloadReport]> {
        guard case .unchanged = await source.approve(requests) else { throw DownloadIssue.reselectRequired }
        let queue = queue, requests = requests
        return await hotspot.run {
            var ids: [UUID] = []
            for request in requests { ids.append(try await queue.enqueue(request)) }
            let enqueued = ids
            try await queue.start()
            return try await downloadBounded {
                var reports: [DownloadReport] = []
                for id in enqueued {
                    for try await event in await queue.events(for: id) {
                        if case .finished(let report) = event { reports.append(report); break }
                    }
                }
                return reports
            }
        }
    }
}
