#if canImport(CoreBluetooth)
import Foundation
import CoreBluetooth
import KoeProtocol

// Construction is inert: CBCentralManager is created only by an explicit radio
// operation. All CoreBluetooth objects/state are confined to this private queue;
// no UI/MainActor, restoration, background scan, logging or automatic commands.
public final class CoreBluetoothRadio: BluetoothRadio, Sendable {
    private let driver = BluetoothDriver()
    public init() {}
    public func availability() async -> BluetoothAvailability { await driver.availability() }
    public func waitForAuthorization() async throws -> BluetoothAvailability { try await driver.authorize() }
    public func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        try await driver.scan(generation: generation, report: report)
    }
    public func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        try await driver.connect(id: id, generation: generation)
    }
    public func connectionDiagnostic(for generation: UUID) async -> BluetoothConnectionDiagnostic? {
        driver.connectionDiagnostic(for: generation)
    }
}

private final class NativeConnection: BluetoothConnection, Sendable {
    let generation: UUID
    private let driver: BluetoothDriver
    private let stream: AsyncStream<BluetoothNotice>
    init(generation: UUID, driver: BluetoothDriver, stream: AsyncStream<BluetoothNotice>) {
        self.generation = generation; self.driver = driver; self.stream = stream
    }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome { try await driver.writeAuthentication(generation, bytes) }
    func readAuthentication() async throws -> BluetoothPacket { try await driver.readAuthentication(generation) }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] { try await readOnlyWindow(command: command, body: body, until: nil).replies }
    func readOnlyWindow(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply {
        try await driver.readWindow(generation, command: command, body: body, until: isComplete)
    }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart {
        guard request.generation == generation else { throw BluetoothFailure.staleGeneration }
        return try await driver.download(generation, request: request)
    }
    func download(_ request: BluetoothDownloadRequest, onSubmitted: @escaping @Sendable (ContinuousClock.Instant) async -> Void) async throws -> BluetoothDownloadStart {
        try await driver.download(generation, request: request, onSubmitted: onSubmitted)
    }
    func hotspotLink() async throws -> any HotspotLink {
        NativeHotspotLink(generation: generation, driver: driver, stream: try await driver.beginHotspot(generation))
    }
    func notices() async -> AsyncStream<BluetoothNotice> { stream }
    func close() async { await driver.close(generation) }
}

private struct NativeHotspotLink: HotspotLink {
    let generation: UUID
    let driver: BluetoothDriver
    let stream: AsyncThrowingStream<HotspotReply, Error>
    func replies() async throws -> AsyncThrowingStream<HotspotReply, Error> { stream }
    func write(command: UInt16, body: Data, submission: UUID) async throws -> SendOutcome {
        try await driver.writeHotspot(generation, command: command, body: body, submission: submission)
    }
}

private final class PeripheralDelegate: NSObject, CBPeripheralDelegate {
    let generation: UUID
    weak var driver: BluetoothDriver?
    init(_ generation: UUID, driver: BluetoothDriver) { self.generation = generation; self.driver = driver }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) { driver?.services(generation, peripheral, error) }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) { driver?.characteristics(generation, peripheral, service, error) }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) { driver?.subscription(generation, characteristic, error) }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) { driver?.notification(generation, characteristic, error) }
}

private final class NativeState: BluetoothOwnedConnection {
    let peripheral: CBPeripheral
    let generation: UUID
    let diagnosticToken: UUID?
    let delegate: PeripheralDelegate
    let pending = BluetoothConnectionWaiters()
    var notices: (stream: AsyncStream<BluetoothNotice>, continuation: AsyncStream<BluetoothNotice>.Continuation) { pending.notices }
    var acquisition: CheckedContinuation<any BluetoothConnection, any Error>? {
        get { pending.acquisition } set { pending.acquisition = newValue }
    }
    var channels: [String: CBCharacteristic] = [:]
    var subscribed: Set<String> = []
    var awaitingAuthentication = false
    var authenticationReplies = 0
    var authentication: Data?
    var reader: CheckedContinuation<BluetoothPacket, any Error>? {
        get { pending.reader } set { pending.reader = newValue }
    }
    let window: BluetoothWindowReader
    var control: BluetoothControlReceiver {
        get { window.control } set { window.control = newValue }
    }
    var usedWindow = false
    var downloadReceiver: BluetoothDownloadReceiver?
    var downloadClosing = false
    var hotspotReceiver: BluetoothHotspotReceiver?
    var closing = false
    var closers: [CheckedContinuation<Void, Never>] {
        get { pending.closers } set { pending.closers = newValue }
    }
    init(_ peripheral: CBPeripheral, generation: UUID, driver: BluetoothDriver, acquisition: CheckedContinuation<any BluetoothConnection, any Error>, diagnosticToken: UUID?) {
        self.peripheral = peripheral; self.generation = generation; self.diagnosticToken = diagnosticToken
        delegate = PeripheralDelegate(generation, driver: driver)
        window = BluetoothWindowReader(generation: generation, pending: pending)
        self.acquisition = acquisition
    }
}

private final class NativeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

private final class BluetoothDriver: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "koe.bluetooth.private")
    private let lifecycle = BluetoothDriverLifecycle<CBCentralManager, CBPeripheral, NativeState>()
    private var central: CBCentralManager? { get { lifecycle.manager } set { lifecycle.manager = newValue } }
    private var discovered: [UUID: CBPeripheral] { get { lifecycle.discovered } set { lifecycle.discovered = newValue } }
    private var authorization: [UUID: CheckedContinuation<BluetoothAvailability, any Error>] {
        get { lifecycle.authorization } set { lifecycle.authorization = newValue }
    }
    private var scanID: UUID? { get { lifecycle.scanID } set { lifecycle.scanID = newValue } }
    private var scanReport: (@Sendable (BluetoothScanEvent) -> Void)? { get { lifecycle.scanReport } set { lifecycle.scanReport = newValue } }
    private var scanReply: CheckedContinuation<Void, any Error>? { get { lifecycle.scanReply } set { lifecycle.scanReply = newValue } }
    private var scanStarted: Bool { get { lifecycle.scanStarted } set { lifecycle.scanStarted = newValue } }
    private var state: NativeState? { get { lifecycle.connection } set { lifecycle.connection = newValue } }
    // Value-only permission to reconnect the selected candidate after a manager
    // retirement; never carries an old CBPeripheral into the new manager.
    private var reconnectIDs: Set<UUID> = []
    func connectionDiagnostic(for generation: UUID) -> BluetoothConnectionDiagnostic? {
        lifecycle.connectDiagnostics.snapshot(for: generation)
    }
    private static let suffix = "-0000-1000-8000-57616C6B697A"
    private static func uuid(_ short: String) -> CBUUID { CBUUID(string: "0000" + short + suffix) }
    private func manager() -> CBCentralManager {
        if let central { return central }
        let value = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        central = value; return value
    }
    private func available() -> BluetoothAvailability {
        switch CBManager.authorization {
        case .denied, .restricted: return .denied
        case .notDetermined: return .pending
        case .allowedAlways:
            if central?.state == .poweredOff { return .poweredOff }
            if central?.state == .unauthorized || central?.state == .unsupported { return .denied }
            return .available
        @unknown default: return .denied
        }
    }
    func availability() async -> BluetoothAvailability {
        await withCheckedContinuation { c in queue.async { c.resume(returning: self.available()) } }
    }
    func authorize() async throws -> BluetoothAvailability {
        let id = UUID(), cancellation = NativeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                if cancellation.isCancelled { c.resume(throwing: CancellationError()); return }
                self.authorization[id] = c
                _ = self.manager()
                self.resolveAuthorization()
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { self.authorization.removeValue(forKey: id)?.resume(throwing: CancellationError()) } }
    }
    private func resolveAuthorization() {
        let value = available()
        guard value != .pending else { return }
        let waiting = authorization.values; authorization.removeAll()
        for c in waiting { c.resume(returning: value) }
    }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        let cancellation = NativeCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in queue.async {
                guard !cancellation.isCancelled else { c.resume(throwing: CancellationError()); return }
                guard self.scanID == nil, self.state == nil else { c.resume(throwing: BluetoothFailure.busy); return }
                // didDiscover has no request token. Use a fresh manager for
                // each window, and reject callbacks from the previous manager
                // by object identity rather than stamping them with a new id.
                self.central?.delegate = nil; self.central = nil
                self.discovered.removeAll(); self.reconnectIDs.removeAll()
                self.scanID = generation; self.scanReport = report; self.scanReply = c; self.scanStarted = false
                _ = self.manager(); self.startScanIfReady()
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { if self.scanID == generation { self.endScan(CancellationError()) } } }
    }
    private func startScanIfReady() {
        guard let id = scanID, !scanStarted, let central else { return }
        switch central.state {
        case .poweredOn:
            discovered.removeAll(); scanStarted = true
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            scanReport?(.started(id))
        case .poweredOff: retire(.poweredOff)
        case .unauthorized: retire(.unauthorized)
        case .unsupported: retire(.unsupported)
        case .resetting: retire(.resetting)
        default: break // coordinator's sole 15s deadline bounds initialization
        }
    }
    private func endScan(_ error: any Error) {
        central?.stopScan(); scanID = nil; scanStarted = false; scanReport = nil
        let c = scanReply; scanReply = nil; c?.resume(throwing: error)
    }
    private func cleanup(_ retired: BluetoothRetiredResources<CBCentralManager, CBPeripheral, NativeState>) {
        retired.manager?.delegate = nil
        if retired.manager?.isScanning == true { retired.manager?.stopScan() }
        for peer in retired.peers { peer.delegate = nil }
        if let owned = retired.connection {
            owned.delegate.driver = nil; owned.peripheral.delegate = nil
            if retired.manager?.state == .poweredOn { retired.manager?.cancelPeripheralConnection(owned.peripheral) }
        }
    }
    private func retire(_ condition: BluetoothControllerCondition) {
        guard let retired = lifecycle.controllerChanged(condition) else { return }
        cleanup(retired)
        if condition == .poweredOff || condition == .unauthorized || condition == .unsupported { reconnectIDs.removeAll() }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard lifecycle.accepts(manager: central) else { return }
        switch central.state {
        case .poweredOff: retire(.poweredOff)
        case .unauthorized: retire(.unauthorized)
        case .unsupported: retire(.unsupported)
        case .resetting: retire(.resetting)
        default:
            resolveAuthorization(); startScanIfReady(); startWaitingConnectIfReady()
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, let generation = scanID, scanStarted else { return }
        discovered[peripheral.identifier] = peripheral
        let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let company: UInt16? = bytes.flatMap { $0.count >= 2 ? UInt16($0[$0.startIndex]) | UInt16($0[$0.startIndex + 1]) << 8 : nil }
        // CB manufacturer data includes company id; domain layout excludes it.
        let payload = bytes.flatMap { $0.count >= 2 ? Data($0.dropFirst(2)) : nil }
        let card = BluetoothAdvertisement(id: peripheral.identifier, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                                          companyID: company, manufacturerData: payload)
        scanReport?(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        let diagnostics = lifecycle.connectDiagnostics
        let token = diagnostics.begin(generation: generation)
        do { try Task.checkCancellation() }
        catch { diagnostics.failed(token, stage: .cancellation, reason: .cancelled, error: error); throw error }
        let cancellation = NativeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard !cancellation.isCancelled else {
                    diagnostics.failed(token, stage: .cancellation, reason: .cancelled, error: CancellationError())
                    c.resume(throwing: CancellationError()); return
                }
                guard self.discovered[id] != nil || self.reconnectIDs.contains(id) else {
                    diagnostics.failed(token, stage: .preflight, reason: .selectedMissing, error: BluetoothFailure.unavailable)
                    c.resume(throwing: BluetoothFailure.unavailable); return
                }
                do { try self.lifecycle.enqueue(BluetoothPendingConnect(id: id, generation: generation, continuation: c,
                    cancelled: { cancellation.isCancelled }, diagnosticToken: token)) }
                catch { c.resume(throwing: error); return }
                self.reconnectIDs.insert(id)
                // A closing old slot is waited out inside THIS attempt's 30s
                // coordinator budget. It must not consume retries with busy.
                self.startWaitingConnectIfReady()
            } }
        } onCancel: {
            cancellation.cancel()
            self.queue.async {
                // Serialize evidence with connect() + submitted(): cancellation
                // may arrive after the last flag check but before submission.
                diagnostics.failed(token, stage: .cancellation, reason: .cancelled, error: CancellationError())
                let waiting = self.lifecycle.waitingConnect?.generation == generation
                if waiting || self.state?.generation == generation {
                    self.cleanup(self.lifecycle.retire(CancellationError(), diagnosticReason: .cancellation))
                }
            }
        }
    }
    private func startWaitingConnectIfReady() {
        guard let waiting = lifecycle.waitingConnect, state == nil else { return }
        guard !waiting.cancelled() else {
            if let token = waiting.diagnosticToken { lifecycle.connectDiagnostics.failed(token, stage: .cancellation, reason: .cancelled, error: CancellationError()) }
            lifecycle.waitingConnect = nil; waiting.continuation.resume(throwing: CancellationError()); return
        }
        let manager = manager()
        switch manager.state {
        case .poweredOn:
            let peer = discovered[waiting.id] ?? manager.retrievePeripherals(withIdentifiers: [waiting.id]).first
            guard let peer else {
                if let token = waiting.diagnosticToken { lifecycle.connectDiagnostics.failed(token, stage: .peerLookup, reason: .retrieveEmpty, error: BluetoothFailure.staleGeneration) }
                lifecycle.waitingConnect = nil; waiting.continuation.resume(throwing: BluetoothFailure.staleGeneration); return
            }
            do {
                guard try lifecycle.acquireWaiting(manager: manager, peer: peer) != nil else { return }
            } catch {
                lifecycle.waitingConnect = nil; waiting.continuation.resume(throwing: error); return
            }
            guard !waiting.cancelled() else {
                if let token = waiting.diagnosticToken { lifecycle.connectDiagnostics.failed(token, stage: .cancellation, reason: .cancelled, error: CancellationError()) }
                waiting.continuation.resume(throwing: CancellationError()); return
            }
            discovered[waiting.id] = peer
            let owned = NativeState(peer, generation: waiting.generation, driver: self, acquisition: waiting.continuation, diagnosticToken: waiting.diagnosticToken)
            lifecycle.waitingConnect = nil; state = owned; peer.delegate = owned.delegate
            manager.connect(peer, options: nil)
            if let token = waiting.diagnosticToken { lifecycle.connectDiagnostics.submitted(token) }
        case .poweredOff: retire(.poweredOff)
        case .unauthorized: retire(.unauthorized)
        case .unsupported: retire(.unsupported)
        case .resetting: retire(.resetting)
        default: break // initialization also belongs to this cancellable attempt
        }
    }
    private func current(_ generation: UUID) -> NativeState? {
        guard let state, state.generation == generation, !state.closing else { return nil }; return state
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central else { central.cancelPeripheralConnection(peripheral); return }
        guard let state, state.peripheral === peripheral, !state.closing else { central.cancelPeripheralConnection(peripheral); return }
        peripheral.discoverServices([Self.uuid("9000"), Self.uuid("9100")])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central else { return }; disconnected(peripheral, diagnosticReason: .nativeConnectFailed)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central else { return }; disconnected(peripheral)
    }
    private func disconnected(_ peripheral: CBPeripheral, diagnosticReason: BluetoothConnectionDiagnostic.Reason = .nativeDisconnected) {
        guard let state, state.peripheral === peripheral else { return }
        state.delegate.driver = nil; peripheral.delegate = nil
        let error: any Error
        do {
            if var download = state.downloadReceiver {
                try download.finishAtPhysicalBarrier()
                guard state.downloadClosing else { throw BluetoothFailure.incompleteWindow }
                state.pending.download?.yield(.windowEnded(generation: state.generation, attempt: download.request.attempt))
                state.pending.download?.finish(); state.pending.download = nil
            } else { try state.control.finishStream() }
            error = BluetoothFailure.disconnected
        } catch let failure { error = failure }
        lifecycle.disconnected(generation: state.generation, error: error, diagnosticReason: diagnosticReason)
        startWaitingConnectIfReady()
    }
    func services(_ generation: UUID, _ peripheral: CBPeripheral, _ error: (any Error)?) {
        guard let state = current(generation), state.peripheral === peripheral else { return }
        guard error == nil, let services = peripheral.services,
              Set(services.map(\.uuid)).isSuperset(of: [Self.uuid("9000"), Self.uuid("9100")]) else { fail(state, BluetoothFailure.invalidGATT, diagnosticStage: .connectGATT, diagnosticReason: .gattServices); return }
        for service in services where [Self.uuid("9000"), Self.uuid("9100")].contains(service.uuid) {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
    func characteristics(_ generation: UUID, _ peripheral: CBPeripheral, _ service: CBService, _ error: (any Error)?) {
        guard let state = current(generation), state.peripheral === peripheral else { return }
        guard error == nil, let chars = service.characteristics else { fail(state, BluetoothFailure.invalidGATT, diagnosticStage: .connectGATT, diagnosticReason: .gattCharacteristics); return }
        for short in service.uuid == Self.uuid("9000") ? ["9001", "9002"] : ["9101", "9102"] {
            guard let char = chars.first(where: { $0.uuid == Self.uuid(short) }), state.channels[short] == nil else { fail(state, BluetoothFailure.invalidGATT, diagnosticStage: .connectGATT, diagnosticReason: .gattCharacteristics); return }
            state.channels[short] = char
            if short.hasSuffix("2") {
                guard char.properties.contains(.notify) else { fail(state, BluetoothFailure.invalidGATT, diagnosticStage: .connectGATT, diagnosticReason: .gattCharacteristics); return }
                peripheral.setNotifyValue(true, for: char)
            } else if !char.properties.contains(.writeWithoutResponse) { fail(state, BluetoothFailure.invalidGATT, diagnosticStage: .connectGATT, diagnosticReason: .gattCharacteristics); return }
        }
    }
    func subscription(_ generation: UUID, _ char: CBCharacteristic, _ error: (any Error)?) {
        guard let state = current(generation) else { return }
        guard error == nil, char.isNotifying, let key = state.channels.first(where: { $0.value === char })?.key else { fail(state, BluetoothFailure.invalidGATT, diagnosticStage: .connectGATT, diagnosticReason: .gattSubscription); return }
        state.subscribed.insert(key)
        if state.channels.count == 4 && state.subscribed == ["9002", "9102"], let c = state.acquisition {
            state.acquisition = nil
            if let token = state.diagnosticToken { lifecycle.connectDiagnostics.succeeded(token) }
            c.resume(returning: NativeConnection(generation: generation, driver: self, stream: state.notices.stream))
        }
    }
    func writeAuthentication(_ generation: UUID, _ bytes: Data) async throws -> SendOutcome {
        try Task.checkCancellation()
        let cancellation = NativeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard !cancellation.isCancelled else { c.resume(throwing: CancellationError()); return }
                guard let state = self.current(generation), let char = state.channels["9001"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
                guard bytes.count == 16, !state.awaitingAuthentication, state.authentication == nil, !state.usedWindow else { c.resume(throwing: BluetoothFailure.invalidAuthentication); return }
                guard state.peripheral.canSendWriteWithoutResponse else { c.resume(returning: .notSent); return }
                state.awaitingAuthentication = true
                state.peripheral.writeValue(bytes, for: char, type: .withoutResponse)
                c.resume(returning: .sent)
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
    }
    func readAuthentication(_ generation: UUID) async throws -> BluetoothPacket {
        try Task.checkCancellation()
        let cancellation = NativeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard !cancellation.isCancelled else { c.resume(throwing: CancellationError()); return }
                guard let state = self.current(generation), state.reader == nil else { c.resume(throwing: BluetoothFailure.disconnected); return }
                if let bytes = state.authentication { state.authentication = nil; c.resume(returning: BluetoothPacket(generation: generation, bytes: bytes)) }
                else if state.awaitingAuthentication { state.reader = c }
                else { c.resume(throwing: BluetoothFailure.invalidAuthentication) }
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
    }
    func readWindow(_ generation: UUID, command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply {
        try Task.checkCancellation()
        let cancellation = NativeCancellation()
        // Check before entering the queue or touching a characteristic.
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        let encoded = try Frame(command: command, body: body).encoded()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard !cancellation.isCancelled else { c.resume(throwing: CancellationError()); return }
                guard let state = self.current(generation), let char = state.channels["9101"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
                guard !state.usedWindow, !state.awaitingAuthentication, state.authentication == nil, state.reader == nil else { c.resume(throwing: BluetoothFailure.busy); return }
                guard state.peripheral.canSendWriteWithoutResponse else { c.resume(throwing: BluetoothFailure.unconfirmedWrite); return }
                do { try state.window.begin(command: command, body: body, until: isComplete, reply: c) }
                catch { c.resume(throwing: error); return }
                state.usedWindow = true
                state.peripheral.writeValue(encoded, for: char, type: .withoutResponse)
                // Explicit 3s collection window. No protocol terminator or idle
                // heuristic; only the requester's check can end it sooner. A later
                // request requires a disconnect barrier, so this timer can only
                // ever find its own generation.
                self.queue.asyncAfter(deadline: .now() + BluetoothWindowReader.limitSeconds) {
                    guard let active = self.current(generation) else { return }
                    do { try active.window.expire() } catch { self.fail(active, error) }
                }
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
    }
    func download(_ generation: UUID, request: BluetoothDownloadRequest, onSubmitted: (@Sendable (ContinuousClock.Instant) async -> Void)? = nil) async throws -> BluetoothDownloadStart {
        try Task.checkCancellation()
        guard request.generation == generation else { throw BluetoothFailure.staleGeneration }
        let encoded = try request.encoded(), cancellation = NativeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard !cancellation.isCancelled else { c.resume(throwing: CancellationError()); return }
                guard let state = self.current(generation), let char = state.channels["9101"], state.acquisition == nil,
                      state.channels.count == 4, state.subscribed == ["9002", "9102"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
                guard state.authenticationReplies == 4 else { c.resume(throwing: BluetoothFailure.invalidAuthentication); return }
                guard !state.usedWindow, !state.awaitingAuthentication, state.authentication == nil, state.reader == nil,
                      state.pending.window == nil, state.pending.download == nil else { c.resume(throwing: BluetoothFailure.busy); return }
                guard state.peripheral.canSendWriteWithoutResponse else { c.resume(throwing: BluetoothFailure.unconfirmedWrite); return }
                do { state.downloadReceiver = try state.control.takeDownload(request) }
                catch { c.resume(throwing: error); return }
                let pair = AsyncThrowingStream<BluetoothDownloadEvent, Error>.makeStream()
                state.pending.download = pair.continuation; state.usedWindow = true
                state.peripheral.writeValue(encoded, for: char, type: .withoutResponse)
                let moment = ContinuousClock.now
                let start = BluetoothDownloadStart(outcome: .sent, events: pair.stream)
                if let onSubmitted {
                    // Capture synchronously at submission, not when an async
                    // observer eventually runs. The consumer maps this instant
                    // into its shared clock origin without resampling "now".
                    Task { await onSubmitted(moment); c.resume(returning: start) }
                } else { c.resume(returning: start) }
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
    }
    func beginHotspot(_ generation: UUID) async throws -> AsyncThrowingStream<HotspotReply, Error> {
        try await withCheckedThrowingContinuation { c in queue.async {
            guard let state = self.current(generation), state.acquisition == nil,
                  state.channels.count == 4, state.subscribed == ["9002", "9102"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
            guard state.authenticationReplies == 4 else { c.resume(throwing: BluetoothFailure.invalidAuthentication); return }
            guard !state.usedWindow, !state.awaitingAuthentication, state.authentication == nil, state.reader == nil,
                  state.pending.window == nil, state.pending.download == nil else { c.resume(throwing: BluetoothFailure.busy); return }
            do { state.hotspotReceiver = try state.control.takeHotspot() }
            catch { c.resume(throwing: error); return }
            let pair = AsyncThrowingStream<HotspotReply, Error>.makeStream(bufferingPolicy: .bufferingNewest(8))
            state.pending.hotspot = pair.continuation; state.usedWindow = true
            c.resume(returning: pair.stream)
        } }
    }
    // Unlike the other operations, a cancelled caller does NOT retire the
    // connection: it is still needed to switch the hotspot off.
    func writeHotspot(_ generation: UUID, command: UInt16, body: Data, submission: UUID) async throws -> SendOutcome {
        let encoded = try HotspotCommandPolicy.encoded(command: command, body: body)
        return try await withCheckedThrowingContinuation { c in queue.async {
            guard let state = self.current(generation), state.hotspotReceiver != nil,
                  let char = state.channels["9101"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
            guard state.peripheral.canSendWriteWithoutResponse else { c.resume(returning: .notSent); return }
            state.hotspotReceiver?.submitted(submission)
            state.peripheral.writeValue(encoded, for: char, type: .withoutResponse)
            c.resume(returning: .sent)
        } }
    }
    private func finishDownloadClose(_ state: NativeState) {
        guard !state.closing else { return }
        state.closing = true; state.downloadClosing = true
        central?.cancelPeripheralConnection(state.peripheral)
        let generation = state.generation
        queue.asyncAfter(deadline: .now() + 5) {
            guard let state = self.state, state.generation == generation else { return }
            // No callback: quarantine manager/peer ownership BEFORE completing the
            // stream. This is a disconnect fallback, never an audio time limit.
            let continuation = state.pending.download; state.pending.download = nil
            let result: Result<Void, any Error>
            do {
                guard var receiver = state.downloadReceiver else { throw BluetoothFailure.incompleteWindow }
                try receiver.finishAtPhysicalBarrier(); result = .success(())
            } catch { result = .failure(error) }
            self.cleanup(self.lifecycle.retire(BluetoothFailure.disconnected, preserveWaitingConnect: true, diagnosticReason: .downloadBarrierTimeout))
            switch result {
            case .success:
                if let receiver = state.downloadReceiver {
                    continuation?.yield(.windowEnded(generation: state.generation, attempt: receiver.request.attempt))
                    continuation?.finish()
                }
            case .failure(let error): continuation?.finish(throwing: error)
            }
            self.startWaitingConnectIfReady()
        }
    }
    func notification(_ generation: UUID, _ char: CBCharacteristic, _ error: (any Error)?) {
        guard let state = self.state, state.generation == generation,
              !state.closing || state.downloadReceiver != nil else { return }
        guard error == nil, let bytes = char.value else { fail(state, BluetoothFailure.disconnected); return }
        if state.channels["9002"] === char {
            guard bytes.count == 16, state.awaitingAuthentication, state.authentication == nil else { fail(state, BluetoothFailure.invalidAuthentication); return }
            state.awaitingAuthentication = false; state.authenticationReplies += 1
            if let reader = state.reader { state.reader = nil; reader.resume(returning: BluetoothPacket(generation: generation, bytes: bytes)) }
            else { state.authentication = bytes }
        } else if state.channels["9102"] === char {
            do {
                if var receiver = state.downloadReceiver {
                    let frames = try receiver.append(BluetoothPacket(generation: generation, bytes: bytes))
                    state.downloadReceiver = receiver
                    for frame in frames { state.pending.download?.yield(.packet(generation: generation, attempt: receiver.request.attempt, bytes: frame)) }
                    if receiver.completed { self.finishDownloadClose(state) }
                } else if var receiver = state.hotspotReceiver {
                    let replies = try receiver.append(BluetoothPacket(generation: generation, bytes: bytes))
                    state.hotspotReceiver = receiver
                    for reply in replies { state.pending.hotspot?.yield(reply) }
                } else { try state.window.append(BluetoothPacket(generation: generation, bytes: bytes)) }
            } catch { fail(state, error) }
        } else { fail(state, BluetoothFailure.staleGeneration) }
    }
    private func drain(_ state: NativeState, _ error: any Error) { state.pending.failOperations(error) }
    private func fail(_ state: NativeState, _ error: any Error,
                      diagnosticStage: BluetoothConnectionDiagnostic.Stage = .notification,
                      diagnosticReason: BluetoothConnectionDiagnostic.Reason = .invalidNotification) {
        guard self.state?.generation == state.generation else { return }
        if state.pending.acquisition != nil, let token = state.diagnosticToken {
            lifecycle.connectDiagnostics.failed(token, stage: diagnosticStage, reason: diagnosticReason, error: error)
        }
        cleanup(lifecycle.retire(error, diagnosticReason: error is CancellationError ? .cancellation : .transportFailure))
    }
    func close(_ generation: UUID) async {
        await withCheckedContinuation { c in queue.async {
            guard let state = self.state, state.generation == generation else { c.resume(); return }
            state.closers.append(c)
            if !state.closing {
                state.closing = true; self.drain(state, BluetoothFailure.disconnected)
                self.central?.cancelPeripheralConnection(state.peripheral)
            }
            self.queue.asyncAfter(deadline: .now() + 5) {
                guard self.state?.generation == generation else { return }
                // No OS callback: destroy the manager/object ownership barrier,
                // finish all waits/notices and quarantine the old peripheral.
                // A waiting next attempt can only use a genuinely new manager.
                self.cleanup(self.lifecycle.retire(BluetoothFailure.disconnected, preserveWaitingConnect: true, diagnosticReason: .closeBarrierTimeout))
                self.startWaitingConnectIfReady()
            }
        } }
    }
}
#endif
