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
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] { try await driver.readWindow(generation, command: command, body: body) }
    func notices() async -> AsyncStream<BluetoothNotice> { stream }
    func close() async { await driver.close(generation) }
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

private final class NativeState {
    let peripheral: CBPeripheral
    let generation: UUID
    let delegate: PeripheralDelegate
    let notices = AsyncStream<BluetoothNotice>.makeStream(bufferingPolicy: .bufferingNewest(8))
    var acquisition: CheckedContinuation<any BluetoothConnection, any Error>?
    var channels: [String: CBCharacteristic] = [:]
    var subscribed: Set<String> = []
    var awaitingAuthentication = false
    var authentication: Data?
    var reader: CheckedContinuation<BluetoothPacket, any Error>?
    var window: BluetoothReadWindow?
    var windowReply: CheckedContinuation<[Data], any Error>?
    var usedWindow = false
    var closing = false
    var closers: [CheckedContinuation<Void, Never>] = []
    init(_ peripheral: CBPeripheral, generation: UUID, driver: BluetoothDriver, acquisition: CheckedContinuation<any BluetoothConnection, any Error>) {
        self.peripheral = peripheral; self.generation = generation; self.acquisition = acquisition
        delegate = PeripheralDelegate(generation, driver: driver)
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
    private var central: CBCentralManager?
    private var authorization: [UUID: CheckedContinuation<BluetoothAvailability, any Error>] = [:]
    private var discovered: [UUID: CBPeripheral] = [:]
    private var scanID: UUID?
    private var scanReport: (@Sendable (BluetoothScanEvent) -> Void)?
    private var scanReply: CheckedContinuation<Void, any Error>?
    private var scanStarted = false
    private var state: NativeState?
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
        case .allowedAlways: return central?.state == .poweredOff ? .poweredOff : .available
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
        case .poweredOff: endScan(BluetoothFailure.poweredOff)
        case .unauthorized, .unsupported: endScan(BluetoothFailure.denied)
        default: break // coordinator's sole 15s deadline bounds initialization
        }
    }
    private func endScan(_ error: any Error) {
        central?.stopScan(); scanID = nil; scanStarted = false; scanReport = nil
        let c = scanReply; scanReply = nil; c?.resume(throwing: error)
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        resolveAuthorization(); startScanIfReady()
        if central.state == .poweredOff || central.state == .unauthorized || central.state == .unsupported {
            if let state {
                state.notices.continuation.yield(central.state == .poweredOff ? .poweredOff : .permissionLost)
                fail(state, BluetoothFailure.unavailable)
            }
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
        let cancellation = NativeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard !cancellation.isCancelled else { c.resume(throwing: CancellationError()); return }
                guard self.state == nil, self.scanID == nil else { c.resume(throwing: BluetoothFailure.busy); return }
                guard let peripheral = self.discovered[id], self.central?.state == .poweredOn else { c.resume(throwing: BluetoothFailure.unavailable); return }
                let state = NativeState(peripheral, generation: generation, driver: self, acquisition: c)
                self.state = state; peripheral.delegate = state.delegate
                self.central?.connect(peripheral, options: nil)
            } }
        } onCancel: { cancellation.cancel(); self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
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
        guard central === self.central else { return }; disconnected(peripheral)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        guard central === self.central else { return }; disconnected(peripheral)
    }
    private func disconnected(_ peripheral: CBPeripheral) {
        guard let state, state.peripheral === peripheral else { return }
        state.notices.continuation.yield(.disconnected)
        drain(state, BluetoothFailure.disconnected)
        state.notices.continuation.finish(); peripheral.delegate = nil
        self.state = nil
        for c in state.closers { c.resume() }; state.closers.removeAll()
    }
    func services(_ generation: UUID, _ peripheral: CBPeripheral, _ error: (any Error)?) {
        guard let state = current(generation), state.peripheral === peripheral else { return }
        guard error == nil, let services = peripheral.services,
              Set(services.map(\.uuid)).isSuperset(of: [Self.uuid("9000"), Self.uuid("9100")]) else { fail(state, BluetoothFailure.invalidGATT); return }
        for service in services where [Self.uuid("9000"), Self.uuid("9100")].contains(service.uuid) {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
    func characteristics(_ generation: UUID, _ peripheral: CBPeripheral, _ service: CBService, _ error: (any Error)?) {
        guard let state = current(generation), state.peripheral === peripheral else { return }
        guard error == nil, let chars = service.characteristics else { fail(state, BluetoothFailure.invalidGATT); return }
        for short in service.uuid == Self.uuid("9000") ? ["9001", "9002"] : ["9101", "9102"] {
            guard let char = chars.first(where: { $0.uuid == Self.uuid(short) }), state.channels[short] == nil else { fail(state, BluetoothFailure.invalidGATT); return }
            state.channels[short] = char
            if short.hasSuffix("2") {
                guard char.properties.contains(.notify) else { fail(state, BluetoothFailure.invalidGATT); return }
                peripheral.setNotifyValue(true, for: char)
            } else if !char.properties.contains(.writeWithoutResponse) { fail(state, BluetoothFailure.invalidGATT); return }
        }
    }
    func subscription(_ generation: UUID, _ char: CBCharacteristic, _ error: (any Error)?) {
        guard let state = current(generation) else { return }
        guard error == nil, char.isNotifying, let key = state.channels.first(where: { $0.value === char })?.key else { fail(state, BluetoothFailure.invalidGATT); return }
        state.subscribed.insert(key)
        if state.channels.count == 4 && state.subscribed == ["9002", "9102"], let c = state.acquisition {
            state.acquisition = nil
            c.resume(returning: NativeConnection(generation: generation, driver: self, stream: state.notices.stream))
        }
    }
    func writeAuthentication(_ generation: UUID, _ bytes: Data) async throws -> SendOutcome {
        try await withCheckedThrowingContinuation { c in queue.async {
            guard let state = self.current(generation), let char = state.channels["9001"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
            guard bytes.count == 16, !state.awaitingAuthentication, state.authentication == nil, !state.usedWindow else { c.resume(throwing: BluetoothFailure.invalidAuthentication); return }
            guard state.peripheral.canSendWriteWithoutResponse else { c.resume(returning: .notSent); return }
            state.awaitingAuthentication = true
            state.peripheral.writeValue(bytes, for: char, type: .withoutResponse)
            c.resume(returning: .sent)
        } }
    }
    func readAuthentication(_ generation: UUID) async throws -> BluetoothPacket {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard let state = self.current(generation), state.reader == nil else { c.resume(throwing: BluetoothFailure.disconnected); return }
                if let bytes = state.authentication { state.authentication = nil; c.resume(returning: BluetoothPacket(generation: generation, bytes: bytes)) }
                else if state.awaitingAuthentication { state.reader = c }
                else { c.resume(throwing: BluetoothFailure.invalidAuthentication) }
            } }
        } onCancel: { self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
    }
    func readWindow(_ generation: UUID, command: UInt16, body: Data) async throws -> [Data] {
        // Check before entering the queue or touching a characteristic.
        try ReadOnlyCommandPolicy.validate(command: command, body: body)
        let encoded = try Frame(command: command, body: body).encoded()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in queue.async {
                guard let state = self.current(generation), let char = state.channels["9101"] else { c.resume(throwing: BluetoothFailure.disconnected); return }
                guard !state.usedWindow, !state.awaitingAuthentication, state.authentication == nil, state.reader == nil else { c.resume(throwing: BluetoothFailure.busy); return }
                guard state.peripheral.canSendWriteWithoutResponse else { c.resume(throwing: BluetoothFailure.unconfirmedWrite); return }
                do { state.window = try BluetoothReadWindow(generation: generation, command: command, body: body) }
                catch { c.resume(throwing: error); return }
                state.usedWindow = true; state.windowReply = c
                state.peripheral.writeValue(encoded, for: char, type: .withoutResponse)
                // Explicit 3s collection window. No protocol terminator or idle
                // heuristic. A later request requires a disconnect barrier.
                self.queue.asyncAfter(deadline: .now() + 3) {
                    guard let active = self.current(generation), let reply = active.windowReply else { return }
                    active.windowReply = nil
                    do { reply.resume(returning: try active.window!.finish(windowEnded: true)) }
                    catch { reply.resume(throwing: error); self.fail(active, error) }
                }
            } }
        } onCancel: { self.queue.async { if let state = self.current(generation) { self.fail(state, CancellationError()) } } }
    }
    func notification(_ generation: UUID, _ char: CBCharacteristic, _ error: (any Error)?) {
        guard let state = current(generation) else { return }
        guard error == nil, let bytes = char.value else { fail(state, BluetoothFailure.disconnected); return }
        if state.channels["9002"] === char {
            guard bytes.count == 16, state.awaitingAuthentication, state.authentication == nil else { fail(state, BluetoothFailure.invalidAuthentication); return }
            state.awaitingAuthentication = false
            if let reader = state.reader { state.reader = nil; reader.resume(returning: BluetoothPacket(generation: generation, bytes: bytes)) }
            else { state.authentication = bytes }
        } else if state.channels["9102"] === char {
            guard state.windowReply != nil else { fail(state, BluetoothFailure.unexpectedResponse); return }
            do { try state.window?.append(BluetoothPacket(generation: generation, bytes: bytes)) }
            catch { fail(state, error) }
        } else { fail(state, BluetoothFailure.staleGeneration) }
    }
    private func drain(_ state: NativeState, _ error: any Error) {
        let acquisition = state.acquisition; state.acquisition = nil; acquisition?.resume(throwing: error)
        let reader = state.reader; state.reader = nil; reader?.resume(throwing: error)
        let reply = state.windowReply; state.windowReply = nil; reply?.resume(throwing: error)
    }
    private func fail(_ state: NativeState, _ error: any Error) {
        guard !state.closing else { return }
        state.closing = true; drain(state, error)
        state.notices.continuation.yield(.disconnected)
        central?.cancelPeripheralConnection(state.peripheral)
    }
    func close(_ generation: UUID) async {
        await withCheckedContinuation { c in queue.async {
            guard let state = self.state, state.generation == generation else { c.resume(); return }
            state.closers.append(c); self.fail(state, BluetoothFailure.disconnected)
            // Bound callers waiting for an OS disconnect callback. Do NOT free
            // the slot on this guard: reconnect remains blocked until the real
            // callback, so an old peripheral cannot be adopted as a new epoch.
            self.queue.asyncAfter(deadline: .now() + 5) {
                guard let active = self.state, active.generation == generation else { return }
                let waiting = active.closers; active.closers.removeAll()
                for c in waiting { c.resume() }
            }
        } }
    }
}
#endif
