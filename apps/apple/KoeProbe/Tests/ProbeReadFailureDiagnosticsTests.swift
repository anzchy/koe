import Foundation
import Testing
import Observation
import KoeProtocol
import KoeTransport
@_spi(CardAccess) import KoeSession
@testable import KoeProbeCore

enum DiagnosticFault: Sendable { case reconnect, reauthenticate, countWindow, listWindow, unknown, noticeCancellation, noticeSpecific, none }
private enum PrivateDiagnosticError: Error { case associated(String) }
private let privateMarker = "RAW_FRAME_KEY_SERIAL_/private/recording-secret.wav"

private actor DiagnosticCancellationGate {
    private var released = false
    private var pending: CheckedContinuation<Void, Never>?
    func wait() async { if !released { await withCheckedContinuation { pending = $0 } } }
    func release() { released = true; pending?.resume(); pending = nil }
}
private actor DiagnosticPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    let fault: DiagnosticFault
    var responses: [Data]
    let events = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, fault: DiagnosticFault) throws {
        self.generation = generation; self.fault = fault
        let information = Data([0x81,0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5,3,0,0,0])
        let serial = Data([0x82]) + Data("SYNTHETIC-DIAG".utf8) + Data(repeating: 0, count: 1)
        let challenge = Data([0xc2,1,0]) + Data(0..<12) + Data([0])
        let completion = Data([0xc3,1,0,1]) + Data(repeating: 0, count: 12)
        responses = try [information, serial, challenge, completion].map {
            try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16))
        }
    }
    func writeAuthentication(_ bytes: Data) throws -> SendOutcome {
        return .sent
    }
    func readAuthentication() throws -> BluetoothPacket {
        if fault == .reauthenticate { throw BluetoothFailure.invalidAuthentication }
        guard !responses.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: responses.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        if fault == .noticeCancellation || fault == .noticeSpecific {
            let gate = DiagnosticCancellationGate()
            events.continuation.yield(.disconnected)
            await withTaskCancellationHandler { await gate.wait() } onCancel: { Task { await gate.release() } }
            if fault == .noticeSpecific { throw BluetoothFailure.incompleteWindow }
            throw CancellationError()
        }
        if fault == .countWindow { throw BluetoothFailure.incompleteWindow }
        if fault == .unknown { throw PrivateDiagnosticError.associated(privateMarker) }
        if command == 0x42 {
            return [try Frame(command: command, body: Data([1,0,0,0,1,0,0,0,7,8,9,10])).encoded()]
        }
        if fault == .listWindow { throw BluetoothFailure.unexpectedResponse }
        return [try Frame(command: command, body: Data("1,synthetic,20260101000000,73;".utf8)).encoded()]
    }
    func notices() -> AsyncStream<BluetoothNotice> { events.stream }
    func close() { events.continuation.yield(.disconnected); events.continuation.finish() }
}
private actor DiagnosticRadio: BluetoothRadio {
    nonisolated let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11,0x22,0x33,0x44,0x55,0x66,0,0,0,2,5]))
    let fault: DiagnosticFault
    var connections = 0
    init(_ fault: DiagnosticFault) { self.fault = fault }
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection {
        connections += 1
        if connections > 1, fault == .reconnect { throw BluetoothFailure.invalidGATT }
        return try DiagnosticPhysical(generation: generation, fault: connections == 1 ? .none : fault)
    }
}
// Register actual observable changes, rather than scheduling/countdown guesses.
@MainActor private func diagnosticUntil(_ condition: @MainActor () -> Bool) async {
    let changes = AsyncStream<Void>.makeStream()
    var iterator = changes.stream.makeAsyncIterator()
    while true {
        let done = withObservationTracking { condition() } onChange: { changes.continuation.yield(()) }
        if done { break }
        _ = await iterator.next()
    }
    changes.continuation.finish()
}

private actor DelayedDiagnosticRuntime: ProbeModelRuntime {
    let events = AsyncStream<ConnectionStatus>.makeStream()
    let card = AdvertisedCard(name: "Get-Synthetic-Diagnostic", companyID: 0x544a, manufacturerData: nil)
    private(set) var connectCalls = 0
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-DIAG"),
        firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    var pending: CheckedContinuation<Void, Never>?
    var readPending: CheckedContinuation<Void, Never>?
    private var diagnosticRequested = false
    private var diagnosticRegistration: CheckedContinuation<Void, Never>?
    private var readRegistration: CheckedContinuation<Void, Never>?
    func states() -> AsyncStream<ConnectionStatus> { events.stream }
    func currentSession() -> SessionContext { session }
    func verify(_ session: SessionContext) {}
    func discover() -> [AdvertisedCard] { [card] }
    func connect(_ id: UUID, device: String, transport: String) { connectCalls += 1 }
    func refresh() async throws -> ListingReadResult {
        await withCheckedContinuation { readPending = $0; readRegistration?.resume(); readRegistration = nil }
        throw ConnectionIssue.interrupted
    }
    func emit(_ state: ConnectionStatus) { events.continuation.yield(state) }
    func waitForReadStart() async {
        if readPending == nil { await withCheckedContinuation { readRegistration = $0 } }
    }
    func waitForDiagnosticRequest() async {
        if !diagnosticRequested { await withCheckedContinuation { diagnosticRegistration = $0 } }
    }
    func release() { let p = pending; pending = nil; p?.resume() }
    func releaseRead() { let p = readPending; readPending = nil; p?.resume() }
    func readFailureDiagnostic() async -> ProbeReadFailureDiagnostic? {
        await withCheckedContinuation {
            pending = $0; diagnosticRequested = true
            diagnosticRegistration?.resume(); diagnosticRegistration = nil
        }
        return ProbeReadFailureDiagnostic(phase: .reconnect, errorCode: .invalidGATT, elapsedMilliseconds: 7)
    }
    func disconnect() { events.continuation.yield(.disconnected) }
}

private actor HeldReadDiagnosticRuntime: ProbeModelRuntime {
    let events = AsyncStream<ConnectionStatus>.makeStream()
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-HELD"),
        firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let diagnostic: ProbeReadFailureDiagnostic?
    private var readPending: CheckedContinuation<Void, Never>?
    private var readRegistration: CheckedContinuation<Void, Never>?
    private var snapshotRegistration: CheckedContinuation<Void, Never>?
    private var snapshotReads = 0
    init(hasSnapshot: Bool) {
        diagnostic = hasSnapshot ? ProbeReadFailureDiagnostic(phase: .readCountWindow, errorCode: .incompleteWindow, elapsedMilliseconds: 9) : nil
    }
    func states() -> AsyncStream<ConnectionStatus> { events.stream }
    func currentSession() -> SessionContext { session }
    func verify(_ session: SessionContext) {}
    func discover() -> [AdvertisedCard] { [] }
    func connect(_ id: UUID, device: String, transport: String) {}
    func refresh() async throws -> ListingReadResult {
        // Deliberately noncooperating cleanup: cancellation cannot release this
        // explicit gate. Terminal UI must remain observable while it is held.
        await withCheckedContinuation { readPending = $0; readRegistration?.resume(); readRegistration = nil }
        throw ConnectionIssue.interrupted
    }
    func waitForReadStart() async {
        if readPending == nil { await withCheckedContinuation { readRegistration = $0 } }
    }
    func readIsHeld() -> Bool { readPending != nil }
    func releaseRead() { let p = readPending; readPending = nil; p?.resume() }
    func readFailureDiagnostic() async -> ProbeReadFailureDiagnostic? {
        snapshotReads += 1; snapshotRegistration?.resume(); snapshotRegistration = nil
        return diagnostic
    }
    func waitForSnapshotRead() async {
        if snapshotReads == 0 { await withCheckedContinuation { snapshotRegistration = $0 } }
    }
    func snapshotReadCount() -> Int { snapshotReads }
    func emit(_ state: ConnectionStatus) { events.continuation.yield(state) }
    func disconnect() { events.continuation.yield(.disconnected) }
}

@Suite @MainActor struct ProbeReadFailureDiagnosticsTests {
    @Test(arguments: [false, true])
    func heldReadPublishesDeliveryProgressAndAvailableSnapshotBeforeCleanup(hasSnapshot: Bool) async throws {
        let runtime = HeldReadDiagnosticRuntime(hasSnapshot: hasSnapshot), model = ProbeModel(runtime: runtime)
        model.confirmed = true
        await model.observe(); await runtime.emit(.ready)
        await diagnosticUntil { model.ready }
        model.list(); await runtime.waitForReadStart()
        await runtime.emit(.failed(.interrupted))
        await diagnosticUntil { !model.ready && model.status.hasPrefix(ProbeModel.message(.interrupted)) }
        #expect(!model.busy && model.rows.isEmpty && !model.summary.contains("当次清单完整"))
        #expect(await runtime.readIsHeld())
        let hasProgress = ["pending_snapshot", "pending_drain", "refreshing_snapshot"].contains {
            model.status.contains("read_diagnostic=" + $0)
        }
        #expect(hasProgress)
        // The already-failing RED path must release its gate, rather than wait
        // forever for a getter the old implementation only calls after drain.
        if hasProgress {
            await runtime.waitForSnapshotRead()
            await diagnosticUntil { model.status.contains("read_diagnostic=pending_drain") }
            #expect(await runtime.readIsHeld())
            #expect(model.status.contains("read_failure") == hasSnapshot)
        }
        await runtime.releaseRead(); await model.waitForOperation(); await model.waitForReadFailureDiagnostic()
        #expect(await runtime.snapshotReadCount() >= 1)
        #expect(model.status.contains("read_failure") == hasSnapshot)
        #expect(model.status.contains(hasSnapshot ? "read_diagnostic=complete" : "read_diagnostic=snapshot_missing"))
    }

    @Test func expectedOldEpochCloseCannotCreateTerminalDiagnostic() async throws {
        let runtime = try ProbeRuntime(radio: DiagnosticRadio(.none))
        let cards = try await runtime.discover(), card = try #require(cards.first)
        try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        let result = try await runtime.refresh()
        #expect(result.isDownloadReady)
        #expect(await runtime.readFailureDiagnostic() == nil)
        #expect(await runtime.sessions.status() == .ready)
        await runtime.disconnect()
    }

    @Test func successfulWindowCannotEraseCapturedTerminalNoticeBeforeExplicitBoundary() {
        let collector = ProbeReadFailureCollector(), token = collector.begin()
        collector.noticed(token, phase: .readCountWindow, kind: .disconnected)
        let terminal = collector.snapshot()
        #expect(terminal?.errorCode == .disconnected)
        collector.succeeded(token)
        #expect(collector.snapshot() == terminal)
        // Completion seals the token even while retaining its terminal fact.
        collector.failed(token, phase: .reconnect, error: BluetoothFailure.invalidGATT)
        #expect(collector.snapshot() == terminal)
        let next = collector.begin()
        #expect(collector.snapshot() == nil)
        collector.noticed(next, phase: .readListWindow, kind: .poweredOff)
        collector.reset()
        #expect(collector.snapshot() == nil)
    }

    @Test(arguments: [DiagnosticFault.reconnect, .reauthenticate, .countWindow, .listWindow, .unknown, .noticeCancellation, .noticeSpecific])
    func originalFailureSurvivesGenericInterruptedAndNeverPublishesPrivateMaterial(fault: DiagnosticFault) async throws {
        let runtime = try ProbeRuntime(radio: DiagnosticRadio(fault)), model = ProbeModel(runtime: runtime)
        await model.observe(); model.confirmed = true
        model.scan(); await model.waitForOperation()
        model.deviceKey = String(repeating: "11", count: 16); model.transportKey = String(repeating: "22", count: 16)
        model.connect(); await model.waitForOperation()
        await diagnosticUntil { model.ready }
        model.list(); await model.waitForOperation()
        await diagnosticUntil { !model.ready }
        let expected: (ProbeReadFailureDiagnostic.Phase, ProbeReadFailureDiagnostic.Code)
        switch fault {
        case .reconnect: expected = (.reconnect, .invalidGATT)
        case .reauthenticate: expected = (.reauthenticate, .invalidAuthentication)
        case .countWindow: expected = (.readCountWindow, .incompleteWindow)
        case .listWindow: expected = (.readListWindow, .unexpectedResponse)
        case .noticeCancellation: expected = (.readCountWindow, .disconnected)
        case .noticeSpecific: expected = (.readCountWindow, .incompleteWindow)
        default: expected = (.readCountWindow, .other)
        }
        await model.waitForReadFailureDiagnostic()
        #expect(await runtime.sessions.status() == .failed(.interrupted))
        let diagnostic = await runtime.readFailureDiagnostic()
        #expect(diagnostic?.phase == expected.0)
        #expect(diagnostic?.errorCode == expected.1)
        #expect((diagnostic?.elapsedMilliseconds ?? -1) >= 0)
        #expect(model.status.hasPrefix(ProbeModel.message(.interrupted)))
        #expect(model.status.contains("stage=\(expected.0.rawValue) error=\(expected.1.rawValue) elapsed_ms="))
        #expect(!model.ready && model.rows.isEmpty && !model.summary.contains("当次清单完整"))
        let output = model.status + model.summary + (diagnostic?.statusText ?? "")
        for marker in [privateMarker, "SYNTHETIC-DIAG", "synthetic", String(repeating: "11", count: 16), String(repeating: "22", count: 16), "/private/", ".wav"] {
            #expect(!output.contains(marker))
        }
        await model.cancel()
        #expect(await runtime.readFailureDiagnostic() == nil)
    }

    @Test func oldTokenCannotReplaceNewSuccessOrResetAndUnknownErrorsAreFixedOther() {
        let collector = ProbeReadFailureCollector(), old = collector.begin()
        collector.failed(old, phase: .reconnect, error: PrivateDiagnosticError.associated(privateMarker))
        #expect(collector.snapshot()?.errorCode == .other)
        #expect(collector.snapshot()?.statusText.contains(privateMarker) == false)
        let new = collector.begin()
        collector.succeeded(new)
        collector.failed(old, phase: .reconnect, error: BluetoothFailure.invalidGATT)
        #expect(collector.snapshot() == nil)
        let reset = collector.begin(); collector.reset()
        collector.failed(reset, phase: .reauthenticate, error: BluetoothFailure.invalidAuthentication)
        #expect(collector.snapshot() == nil)
        let protocolFailures: [(ProtocolFailure, ProbeReadFailureDiagnostic.Code)] = [
            (.malformedFrame, .malformedFrame), (.oversizedBody, .oversizedBody), (.badCRC, .badCRC),
            (.truncated, .truncated), (.invalidList, .invalidList), (.unknownCount, .unknownCount),
            (.incompleteList, .incompleteList), (.timeout, .timeout)
        ]
        for (failure, code) in protocolFailures {
            let token = collector.begin()
            collector.failed(token, phase: .readCountWindow, error: failure)
            #expect(collector.snapshot()?.errorCode == code)
            #expect(collector.snapshot()?.phase == .readCountWindow)
        }
        let cancellations: [any Error] = [CancellationError(), ConnectionIssue.cancelled]
        for cancellation in cancellations {
            let token = collector.begin()
            collector.noticed(token, phase: .readListWindow, kind: .disconnected)
            collector.failed(token, phase: .reauthenticate, error: cancellation)
            #expect(collector.snapshot()?.phase == .readListWindow)
            #expect(collector.snapshot()?.errorCode == .disconnected)
            collector.failed(token, phase: .readListWindow, error: BluetoothFailure.incompleteWindow)
            #expect(collector.snapshot()?.errorCode == .incompleteWindow)
        }
    }

    @Test(arguments: ["connect", "read", "disconnect"])
    func delayedDiagnosticCannotOverwriteNewOperation(next: String) async throws {
        let runtime = DelayedDiagnosticRuntime(), model = ProbeModel(runtime: runtime)
        model.confirmed = true
        await model.observe(); await runtime.emit(.ready)
        await diagnosticUntil { model.ready }
        model.list(); await runtime.waitForReadStart()
        await runtime.emit(.failed(.interrupted))
        await runtime.releaseRead(); await model.waitForOperation()
        await runtime.waitForDiagnosticRequest()
        #expect(!model.ready && model.rows.isEmpty && !model.busy)
        if next == "disconnect" { await model.cancel() }
        else if next == "connect" {
            // A terminal read retired the previous discovery. Establish an
            // actual returned selection before exercising a new connect owner.
            model.scan(); await model.waitForOperation()
            let calls = await runtime.connectCalls
            model.connect(); await model.waitForOperation()
            #expect(await runtime.connectCalls == calls + 1)
        }
        else {
            await runtime.emit(.ready); await diagnosticUntil { model.ready }
            model.list(); await runtime.waitForReadStart()
        }
        let status = model.status
        await runtime.release()
        await model.waitForReadFailureDiagnostic()
        #expect(model.status == status && !model.status.contains("read_failure"))
        if next == "read" { await runtime.releaseRead(); await model.waitForOperation() }
    }
}
