import Foundation
import Network
import Testing
import KoeTestSupport
@testable import KoeTransport

// Stands in for NWConnection. The test decides every state and when it arrives.
private final class ScriptedLink: LocalNetworkLink, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var states: (@Sendable (NWConnection.State) -> Void)?
    private var route: LocalNetworkPath?
    private var cancels = 0
    private var sent = 0
    private let holdsCancel: Bool
    init(route: LocalNetworkPath? = nil, holdsCancel: Bool = false) { self.route = route; self.holdsCancel = holdsCancel }

    func start(on queue: DispatchQueue, states: @escaping @Sendable (NWConnection.State) -> Void) {
        lock.withLock { self.queue = queue; self.states = states }
    }
    func path() -> LocalNetworkPath? { lock.withLock { route } }
    func send(_ bytes: Data, completion: @escaping @Sendable (NWError?) -> Void) { lock.withLock { sent += 1 }; completion(nil) }
    func receive(upTo maximum: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void) { completion(nil, true, nil) }
    func cancel() {
        lock.withLock { cancels += 1 }
        if !holdsCancel { emit(.cancelled) }
    }
    // Queued behind everything already sent, like a real connection's callbacks.
    func emit(_ state: NWConnection.State, route newRoute: LocalNetworkPath? = nil) {
        let (queue, states) = lock.withLock { (self.queue, self.states) }
        queue?.async {
            if let newRoute { self.lock.withLock { self.route = newRoute } }
            states?(state)
        }
    }
    var isStarted: Bool { lock.withLock { states != nil } }
    var cancelCount: Int { lock.withLock { cancels } }
    var sentCount: Int { lock.withLock { sent } }
}
// Time runs out only when the test says so.
private final class ManualDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (DispatchQueue, @Sendable () -> Void)?
    func arm(_ queue: DispatchQueue, _ fire: @escaping @Sendable () -> Void) { lock.withLock { pending = (queue, fire) } }
    func expire() {
        let armed = lock.withLock { pending }
        if let (queue, fire) = armed { queue.async(execute: fire) }
    }
    var isArmed: Bool { lock.withLock { pending != nil } }
}
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}
private func route(_ status: NWPath.Status, _ reason: NWPath.UnsatisfiedReason = .notAvailable, required: Bool = false) -> LocalNetworkPath {
    LocalNetworkPath(status: status, reason: reason, usesRequiredInterface: required)
}
private let onWiFi = route(.satisfied, required: true)
private let denied = route(.unsatisfied, .localNetworkDenied)

private struct ConnectBench {
    let link: ScriptedLink
    let deadline = ManualDeadline()
    let attempt: Task<any WiFiByteStream, any Error>
    init(_ link: ScriptedLink) async throws {
        self.link = link
        let deadline = deadline
        let connector = LocalNetworkConnector(link: { _ in link }, deadline: { _, queue, fire in deadline.arm(queue, fire) })
        let endpoint = try WiFiEndpoint(address: "127.0.0.1", port: 9)
        attempt = Task { try await connector.connect(to: endpoint, timeout: .seconds(1)) }
        try await downloadEventually { link.isStarted && deadline.isArmed }
    }
    func failure() async throws -> WiFiTransferFailure? {
        let attempt = attempt
        do { _ = try await downloadBounded { try await attempt.value }; return nil }
        catch let failure as WiFiTransferFailure { return failure }
    }
}

@Suite(.ownThreads) struct WiFiConnectorTests {
    // Creates a connection object but never starts it.
    @Test func theOnlyPublicConnectorRequiresWiFi() throws {
        let endpoint = try WiFiEndpoint(address: "127.0.0.1", port: 9)
        let link = try #require(try LocalNetworkConnector().link(to: endpoint) as? SystemNetworkLink)
        #expect(link.connection.parameters.requiredInterfaceType == .wifi)
        #expect(link.connection.parameters.prohibitedInterfaceTypes == [.cellular])
        #expect(link.connection.parameters.preferNoProxies)
    }

    @Test func onlyReasonsTheSystemGivesAreNamed() {
        let cases: [(LocalNetworkPath?, NWError?, WiFiTransferFailure)] = [
            (onWiFi, .posix(.ECONNREFUSED), .connectionRefused),
            (denied, .posix(.ENETDOWN), .localNetworkDenied),
            (denied, nil, .localNetworkDenied),
            (route(.unsatisfied, .wifiDenied), .posix(.ENETDOWN), .wifiUnavailable),
            (route(.unsatisfied), .posix(.ENETDOWN), .wifiUnavailable),
            (route(.unsatisfied, required: true), .posix(.ENETDOWN), .connectionFailed),
            (route(.unsatisfied, .vpnInactive), .posix(.ENETDOWN), .connectionFailed),
            (route(.unsatisfied, .cellularDenied), .posix(.ENETDOWN), .connectionFailed),
            (onWiFi, nil, .timedOut),
            (onWiFi, .posix(.ETIMEDOUT), .timedOut),
            (nil, nil, .timedOut),
            (onWiFi, .posix(.EHOSTUNREACH), .connectionFailed),
            (nil, .posix(.ENETDOWN), .connectionFailed)
        ]
        for (index, item) in cases.enumerated() {
            #expect(LocalNetworkVerdict.failure(path: item.0, error: item.1) == item.2, "case \(index)")
        }
    }

    @Test func allowingAccessWhileThePromptIsOpenConnects() async throws {
        let bench = try await ConnectBench(ScriptedLink(route: denied))
        bench.link.emit(.waiting(.posix(.ENETDOWN)))
        bench.link.emit(.preparing, route: onWiFi)
        bench.link.emit(.ready)
        bench.deadline.expire() // too late to matter
        #expect(try await bench.failure() == nil)
        #expect(bench.link.cancelCount == 0)
        let stream = try await bench.attempt.value
        await stream.close()
        #expect(bench.link.cancelCount == 1)
    }

    // The route names another reason first, so failing before the time is up gives a
    // different answer.
    @Test func denialIsReportedOnlyAtTheDeadlineAndClosesTheConnection() async throws {
        let bench = try await ConnectBench(ScriptedLink(route: route(.unsatisfied)))
        bench.link.emit(.waiting(.posix(.ENETDOWN)))
        bench.link.emit(.preparing)
        bench.link.emit(.waiting(.posix(.ENETDOWN)), route: denied)
        bench.deadline.expire()
        #expect(try await bench.failure() == .localNetworkDenied)
        #expect(bench.link.cancelCount == 1)
    }

    @Test func noWiFiAndNoAnswerAreDifferentAtTheDeadline() async throws {
        let offline = try await ConnectBench(ScriptedLink(route: route(.unsatisfied)))
        offline.link.emit(.waiting(.posix(.ENETDOWN)))
        offline.deadline.expire()
        #expect(try await offline.failure() == .wifiUnavailable)
        let silent = try await ConnectBench(ScriptedLink(route: onWiFi))
        silent.link.emit(.preparing)
        silent.deadline.expire()
        #expect(try await silent.failure() == .timedOut)
        #expect(offline.link.cancelCount == 1 && silent.link.cancelCount == 1)
    }

    @Test func refusalNeedsNoDeadline() async throws {
        let bench = try await ConnectBench(ScriptedLink(route: onWiFi))
        bench.link.emit(.waiting(.posix(.ECONNREFUSED)))
        #expect(try await bench.failure() == .connectionRefused)
        #expect(bench.link.cancelCount == 1)
    }

    @Test func aConnectionThatIsNotOnWiFiIsClosedUnused() async throws {
        let bench = try await ConnectBench(ScriptedLink(route: route(.satisfied)))
        bench.link.emit(.ready)
        #expect(try await bench.failure() == .wifiUnavailable)
        #expect(bench.link.cancelCount == 1 && bench.link.sentCount == 0)
    }

    @Test func cancellingDuringThePromptReturnsOnlyAfterTheSocketIsGone() async throws {
        let bench = try await ConnectBench(ScriptedLink(route: denied, holdsCancel: true)), log = EventLog()
        let attempt = bench.attempt
        let watcher = Task { _ = try? await attempt.value; log.add("returned") }
        bench.link.emit(.waiting(.posix(.ENETDOWN)))
        attempt.cancel()
        try await downloadEventually { bench.link.cancelCount == 1 }
        log.add("released")
        bench.link.emit(.cancelled)
        await #expect(throws: CancellationError.self) { try await downloadBounded { try await attempt.value } }
        await watcher.value
        #expect(log.all == ["released", "returned"])
    }

    // A second resume of any waiter would trap; a lost one would hang here.
    enum Event: CaseIterable, Sendable { case ready, expire, cancel, peerFailure }
    @Test func everyOrderOfCompetingEndingsResumesOnce() async throws {
        for first in Event.allCases {
            for second in Event.allCases where second != first {
                for third in Event.allCases where third != first && third != second {
                    let bench = try await ConnectBench(ScriptedLink(route: onWiFi)), attempt = bench.attempt
                    for event in [first, second, third] {
                        switch event {
                        case .ready: bench.link.emit(.ready)
                        case .expire: bench.deadline.expire()
                        case .cancel: attempt.cancel()
                        case .peerFailure: bench.link.emit(.failed(.posix(.ECONNRESET)))
                        }
                    }
                    let result = await attempt.result
                    if case .success(let stream) = result {
                        await withTaskGroup(of: Void.self) { group in
                            group.addTask { await stream.close() }
                            group.addTask { await stream.close() }
                        }
                    }
                    #expect(bench.link.cancelCount == 1)
                }
            }
        }
    }
}
