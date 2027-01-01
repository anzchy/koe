import Foundation
import KoeDownload
import KoeTransport
import Network
import os
import Testing
@testable import KoeAppCore

/// The card's file service on 127.0.0.1, with a port that the system chooses. Nothing leaves
/// this Mac. The bytes are written here on their own, not with KoeKit's encoder.
final class LoopbackCard: @unchecked Sendable {
    enum Reply: Sendable {
        case whole
        /// Ends the connection after this many bytes of the file.
        case breaks(after: Int)
        /// Not the card's protocol.
        case foreign
    }
    enum Failure: Error { case notStarted }

    // Everything below is used only on `queue`.
    private let queue = DispatchQueue(label: "koe.test.app-card")
    private let listener: NWListener
    private let files: [String: Data]
    private var replies: [String: Reply]
    private var connections: [NWConnection] = []
    private var requests: [String] = []
    private var heldName: String?
    private var held: (@Sendable () -> Void)?

    init(files: [String: Data], replies: [String: Reply]) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.files = files
        self.replies = replies
    }

    func start() async throws -> UInt16 {
        let ports = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: if let port = self?.listener.port { ports.continuation.yield(port.rawValue) }
            case .failed, .cancelled: ports.continuation.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        for await port in ports.stream { return port }
        throw Failure.notStarted
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            for connection in self.connections { connection.cancel() }
        }
    }

    /// The files asked for, in order.
    var served: [String] { queue.sync { requests } }
    /// Also counts connections that asked for nothing.
    var connectionCount: Int { queue.sync { connections.count } }

    /// For the requests from now on.
    func answer(_ name: String, with reply: Reply) { queue.sync { replies[name] = reply } }

    /// The request for this file gets no answer until `release`.
    func hold(_ name: String) { queue.sync { heldName = name } }
    var isHolding: Bool { queue.sync { held != nil } }
    func release() {
        queue.sync {
            let answer = held
            held = nil
            answer?()
        }
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 16, maximumLength: 16) { [weak self] head, _, _, _ in
            guard let self, let head, head.count == 16 else { connection.cancel(); return }
            let length = Int(head[head.startIndex + 8]) // the names here are short
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] name, _, _, _ in
                guard let self, let name else { connection.cancel(); return }
                self.answer(String(decoding: name, as: UTF8.self), on: connection)
            }
        }
    }

    private func answer(_ name: String, on connection: NWConnection) {
        requests.append(name)
        let bytes = reply(to: name)
        let send: @Sendable () -> Void = {
            connection.send(content: bytes, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        }
        if heldName == name {
            heldName = nil
            held = send
        } else {
            send()
        }
    }

    private func reply(to name: String) -> Data {
        let content = files[name] ?? Data()
        let size = Self.frame(2, Self.word(UInt32(content.count)))
        switch replies[name] ?? .whole {
        case .whole: return size + Self.frame(3, content) + Self.frame(5, Data())
        case .breaks(let count): return size + Self.frame(3, Data(content.prefix(count)))
        case .foreign: return Data("HTTP/1.1 200 OK\r\n\r\n".utf8)
        }
    }

    private static func word(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    private static func frame(_ type: UInt32, _ body: Data) -> Data {
        Data(repeating: 0xfc, count: 4) + word(type) + word(UInt32(body.count)) + word(0) + body
    }
}

/// Connects to `LoopbackCard`, whatever address is asked for. KoeKit's own connector only
/// uses Wi-Fi, and its tests cover it.
final class LoopbackNetwork: WiFiByteConnecting {
    private struct State: Sendable {
        var failure: WiFiTransferFailure?
        var open = 0
    }
    private let port: UInt16
    private let state = OSAllocatedUnfairLock(initialState: State())
    init(port: UInt16) { self.port = port }

    /// Connections that were opened and not closed yet.
    var openCount: Int { state.withLock { $0.open } }
    func fail(with failure: WiFiTransferFailure?) { state.withLock { $0.failure = failure } }

    func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream {
        if let failure = state.withLock({ $0.failure }) { throw failure }
        guard let port = NWEndpoint.Port(rawValue: port) else { throw WiFiTransferFailure.invalidEndpoint }
        let counter = state
        let stream = LoopbackStream(NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)) { counter.withLock { $0.open -= 1 } }
        state.withLock { $0.open += 1 }
        do {
            try await stream.open()
            return stream
        } catch {
            await stream.close()
            throw error
        }
    }
}

// Its state is used only on `queue`, which also runs every callback.
private final class LoopbackStream: WiFiByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "koe.test.app-stream")
    private let onEnd: @Sendable () -> Void
    private var opening: CheckedContinuation<Void, any Error>?
    private var closers: [CheckedContinuation<Void, Never>] = []
    private var isStopped = false
    private var isGone = false

    init(_ connection: NWConnection, onEnd: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.onEnd = onEnd
    }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, any Error>) in
                queue.async {
                    self.opening = waiting
                    // Cancelled before it was started: there will be no callback.
                    guard !self.isStopped else { self.changed(.cancelled); return }
                    self.connection.stateUpdateHandler = { [weak self] in self?.changed($0) }
                    self.connection.start(queue: self.queue)
                }
            }
        } onCancel: { queue.async { self.stop() } }
    }

    private func changed(_ state: NWConnection.State) {
        switch state {
        case .ready: opened(.success(()))
        case .waiting, .failed: opened(.failure(WiFiTransferFailure.connectionFailed))
        case .cancelled:
            opened(.failure(CancellationError()))
            isGone = true
            connection.stateUpdateHandler = nil
            onEnd()
            for waiting in closers { waiting.resume() }
            closers = []
        default: break
        }
    }

    private func opened(_ result: Result<Void, any Error>) {
        opening?.resume(with: result)
        opening = nil
    }

    private func stop() {
        guard !isStopped else { return }
        isStopped = true
        connection.cancel()
    }

    func send(_ bytes: Data) async throws {
        try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, any Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if error == nil { waiting.resume() } else { waiting.resume(throwing: WiFiTransferFailure.disconnected) }
            })
        }
    }

    func receive(upTo maximum: Int) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Data?, any Error>) in
                queue.async {
                    guard !self.isStopped else { waiting.resume(throwing: CancellationError()); return }
                    self.connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isEnd, _ in
                        if let data, !data.isEmpty {
                            waiting.resume(returning: data)
                        } else if self.isStopped {
                            waiting.resume(throwing: CancellationError())
                        } else if isEnd {
                            waiting.resume(returning: nil)
                        } else {
                            waiting.resume(throwing: WiFiTransferFailure.disconnected)
                        }
                    }
                }
            }
        } onCancel: { queue.async { self.stop() } }
    }

    func close() async {
        await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.isGone { waiting.resume() } else { self.closers.append(waiting) }
                self.stop()
            }
        }
    }
}

/// The user joins as soon as the hotspot is on, and the system returns when it is off.
actor JoiningNetwork: NetworkReader {
    private let radio: DemoRadio
    private var joins = true
    init(_ radio: DemoRadio) { self.radio = radio }

    /// The user never joins.
    func stayAway() { joins = false }
    func wifi() async -> WiFiReading {
        let isOn = await radio.isHotspotOn
        return isOn && joins ? .card : .home
    }
    func systemReportsNetwork() -> Bool { true }
}

/// How long each check of the list is good for, in the order of the checks. Then as in the app.
final class ApprovalLifetimes: Sendable {
    private let coming: OSAllocatedUnfairLock<[Duration]>
    init(_ coming: [Duration]) { self.coming = OSAllocatedUnfairLock(initialState: coming) }
    func next() -> Duration { coming.withLock { $0.isEmpty ? WiFiDownloadTiming().approvalLifetime : $0.removeFirst() } }
}

/// Whether the switch still waits between its readings.
private final class Patience: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var isOver: Bool { state.withLock { $0 } }
    func end() { state.withLock { $0 = true } }
}

/// The simulated card with its hotspot and a real file service, the real library in an
/// isolated folder, and the switch with invented network states.
@MainActor struct WiFiFixture {
    let server: LoopbackCard
    let sockets: LoopbackNetwork
    let base: DownloadFixture
    let reader: JoiningNetwork
    let marker: MemorySwitchMarker
    let network: NetworkSwitchModel
    let store: MemoryCredentialStore
    private let patience = Patience()
    var downloads: DownloadModel { base.downloads }
    var radio: DemoRadio { base.radio }

    /// `close` is how long the card has to confirm the closing. Short only for a card that
    /// never does, because that is known only when the time is over.
    init(_ names: [String] = ["one"], replies: [String: LoopbackCard.Reply] = [:], in folder: TestFolder? = nil,
         storage: DownloadStorage = DownloadStorage(), marker: MemorySwitchMarker = MemorySwitchMarker(),
         approvals: [Duration] = [], close: Duration = .seconds(10), hasLogin: Bool = true,
         closing: StuckClosing? = nil) async throws {
        let files = names.map { ($0, DownloadFixture.audio($0)) }
        server = try LoopbackCard(files: Dictionary(uniqueKeysWithValues: files), replies: replies)
        sockets = LoopbackNetwork(port: try await server.start())
        let lifetimes = ApprovalLifetimes(approvals)
        let route = WiFiRoute(network: sockets, endpoint: { try WiFiEndpoint(address: "127.0.0.1", port: 1) },
                              hotspot: HotspotTiming(open: .seconds(10), close: close),
                              transfer: { WiFiDownloadTiming(connect: .seconds(10), trailingQuiet: .milliseconds(50),
                                                             approvalLifetime: lifetimes.next()) })
        base = try await DownloadFixture(names, in: folder, storage: storage, wifi: route, closing: closing)
        reader = JoiningNetwork(base.radio)
        self.marker = marker
        let login = try HotspotLogin.make(name: SyntheticHotspot.name, phrase: SyntheticHotspot.phrase).get()
        store = MemoryCredentialStore(hasLogin ? [.hotspot: [Synthetic.card.serial: login.stored]] : [:])
        let patience = patience
        let pause: Pause = { _ in if !patience.isOver { try? await Task.sleep(for: .milliseconds(1)) } }
        let logins = HotspotLoginModel(store: store, pasteboard: StubPasteboard()) { try? await Task.sleep(for: $0) }
        // Longer than any test waits. Without pauses, as after `letGo`, it is over soon.
        network = NetworkSwitchModel(reader: reader, marker: marker, login: logins, pause: pause, joinLimit: 20_000,
                                     downloads: base.downloads)
    }

    // The time limit of the suite cancels only the test. The steps of the models run in tasks
    // of their own, so if a broken rule keeps them waiting, a test that waits for them would
    // never end. Every wait without an end of its own goes through here.
    func lettingGoIfCancelled<Value: Sendable>(_ wait: @MainActor () async -> Value) async -> Value {
        await withTaskCancellationHandler {
            await wait()
        } onCancel: {
            Task { await self.letGo() }
        }
    }

    /// Opens whatever holds a step, and ends the download and the switch.
    private func letGo() async {
        server.release()
        server.stop()
        patience.end()
        await radio.hold { _ in false }
        await radio.release()
        await store.release()
        network.cancel()
        downloads.cancelAll()
    }

    func settle() async { await lettingGoIfCancelled { await network.settle() } }
    func settleDownloads() async { await lettingGoIfCancelled { await downloads.settle() } }
    func perform(_ action: DownloadAction) async { await lettingGoIfCancelled { await base.perform(action) } }
    func endForQuit() async { await lettingGoIfCancelled { await network.endForQuit() } }
    func stopDownloads() async -> Bool { await lettingGoIfCancelled { await downloads.stop() } }
    func closeLibrary() async -> Bool { await lettingGoIfCancelled { await base.app.close() } }

    /// Ends within its own time, so that a broken rule is reported and holds nothing up.
    func wait(until condition: () async -> Bool) async -> Bool { await base.card.wait(tries: 1_000, until: condition) }

    /// Chooses everything and asks for a transfer over Wi-Fi.
    func choose() {
        base.card.model.list.selectAllNew()
        downloads.start(from: base.card.model, switching: network)
    }

    /// Does what asks for the login, and stops where the keychain would ask the user.
    func startUntilReadingLogin(_ ask: () -> Void) async -> Bool {
        await store.hold(.read)
        ask()
        return await wait { await store.waiting == 1 }
    }

    /// The same, up to the question whether to switch.
    func offer() async -> Bool {
        choose()
        return await isAsked()
    }

    /// Starts and stops at the first request of the check for the whole batch.
    func startUntilApproving() async -> Bool {
        await radio.hold { $0 == .list }
        choose()
        while true {
            guard await wait(until: { await radio.isHolding }) else { return false }
            if downloads.phase == .running(.approving) { return true }
            await radio.hold { $0 == .list }
            await radio.release()
        }
    }

    func isAsked() async -> Bool { await wait { network.phase == .confirming([]) } }

    /// The download needs the user or is over, and the switch has its result.
    func isOver() async -> Bool {
        await wait {
            guard !network.isSwitching else { return false }
            switch downloads.phase {
            case .paused, .finished: return true
            case .idle, .running, .stopping: return false
            }
        }
    }

    /// The whole way with a user who agrees.
    func run() async -> Bool {
        guard await offer() else { return false }
        network.start()
        return await isOver()
    }

    /// The user has read the result of the switch.
    func finishSwitch() async {
        network.finish()
        await settle()
    }

    var report: SwitchReport? {
        if case .finished(let report) = network.phase { report } else { nil }
    }

    func close() async {
        #expect(await closeLibrary())
        server.stop()
    }
}
