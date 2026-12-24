import Foundation
import Testing
import KoeProtocol
@testable import KoeTransport

@Suite struct CoreBluetoothWindowTests {
    @Test func responseFrameAndBodyBudgetsCannotBeBypassedByRepeatedFrames() throws {
        let generation = UUID()
        var window = try BluetoothReadWindow(generation: generation, command: 0x42, body: Data())
        let packet = BluetoothPacket(generation: generation, bytes: try Frame(command: 0x42).encoded())
        for _ in 0..<ReceiveLimits.maximumWindowFrames { try window.append(packet) }
        #expect(try window.finish(windowEnded: true).count == ReceiveLimits.maximumWindowFrames)
        #expect(throws: BluetoothFailure.responseLimit) { try window.append(packet) }
        var body = try BluetoothReadWindow(generation: generation, command: 0x42, body: Data())
        let large = BluetoothPacket(generation: generation, bytes: try Frame(command: 0x42, body: Data(repeating: 0, count: 8192)).encoded())
        for _ in 0..<4 { try body.append(large) }
        #expect(throws: BluetoothFailure.responseLimit) { try body.append(large) }
    }
    @Test func wholeWindowIncludesMultipleFramesAndCannotEndAtFirstSuccess() throws {
        let generation = UUID()
        var window = try BluetoothReadWindow(generation: generation, command: 0x43, body: Data([1,0,0,0,5,0,0,0]))
        let frame = try Frame(command: 0x43, body: Data("1,a,20260101000000,73;".utf8)).encoded()
        try window.append(BluetoothPacket(generation: generation, bytes: frame))
        #expect(throws: BluetoothFailure.incompleteWindow) { try window.finish(windowEnded: false) }
        try window.append(BluetoothPacket(generation: generation, bytes: frame))
        #expect(try window.finish(windowEnded: true).count == 2)
    }
    @Test func staleEpochLateErrorBadCRCAndTruncationReject() throws {
        let generation = UUID(), body = Data([1,0,0,0,5,0,0,0])
        let valid = try Frame(command: 0x43).encoded()
        var stale = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        #expect(throws: BluetoothFailure.staleGeneration) { try stale.append(BluetoothPacket(generation: UUID(), bytes: valid)) }
        var late = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        try late.append(BluetoothPacket(generation: generation, bytes: valid))
        #expect(throws: BluetoothFailure.unexpectedResponse) {
            try late.append(BluetoothPacket(generation: generation, bytes: Frame(command: 0x0543).encoded()))
        }
        #expect(throws: BluetoothFailure.unexpectedResponse) { try late.finish(windowEnded: true) }
        var crc = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        var damaged = valid; damaged[8] ^= 1
        #expect(throws: ProtocolFailure.badCRC) { try crc.append(BluetoothPacket(generation: generation, bytes: damaged)) }
        var truncated = try BluetoothReadWindow(generation: generation, command: 0x43, body: body)
        try truncated.append(BluetoothPacket(generation: generation, bytes: valid.dropLast()))
        #expect(throws: ProtocolFailure.truncated) { try truncated.finish(windowEnded: true) }
    }
    @Test func destructiveTimeDownloadAndUnknownCommandsCannotOpenAWindow() {
        for command: UInt16 in [0x0040, 0x0044, 0x0045, 0x0046, 0xffff] {
            #expect(throws: TransportFailure.forbiddenCommand) { try BluetoothReadWindow(generation: UUID(), command: command, body: Data()) }
        }
    }
}

private final class OfflineOwnedConnection: BluetoothOwnedConnection {
    let generation = UUID()
    var closing = false
    let pending = BluetoothConnectionWaiters()
}
@Suite @MainActor struct CoreBluetoothLifecycleTests {
    @Test(arguments: [BluetoothControllerCondition.poweredOff, .unauthorized, .unsupported, .resetting], [false, true])
    func terminalControllerStateFinishesEveryWaitEvenAfterScanStarted(condition: BluetoothControllerCondition, started: Bool) async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        let manager = NSObject(), peer = NSObject(), owned = OfflineOwnedConnection()
        lifecycle.manager = manager; lifecycle.discovered[UUID()] = peer; lifecycle.connection = owned
        lifecycle.scanID = UUID(); lifecycle.scanStarted = started
        let acquisition = Task { @MainActor in try await withCheckedThrowingContinuation { owned.pending.acquisition = $0 } }
        let reader = Task { @MainActor in try await withCheckedThrowingContinuation { owned.pending.reader = $0 } }
        let window = Task { @MainActor in try await withCheckedThrowingContinuation { owned.pending.window = $0 } }
        let closing = Task { @MainActor in await withCheckedContinuation { owned.pending.closers.append($0) } }
        let authorization = Task { @MainActor in try await withCheckedThrowingContinuation { lifecycle.authorization[UUID()] = $0 } }
        let scanning = Task { @MainActor in try await withCheckedThrowingContinuation { lifecycle.scanReply = $0 } }
        for _ in 0..<10000 {
            if owned.pending.acquisition != nil, owned.pending.reader != nil, owned.pending.window != nil,
               !owned.pending.closers.isEmpty, !lifecycle.authorization.isEmpty, lifecycle.scanReply != nil { break }
            await Task.yield()
        }
        try #require(owned.pending.acquisition != nil && lifecycle.scanReply != nil && !lifecycle.authorization.isEmpty)
        let retired = try #require(lifecycle.controllerChanged(condition)), error = try #require(condition.failure)
        #expect(retired.manager === manager)
        #expect(lifecycle.manager == nil && lifecycle.connection == nil && lifecycle.discovered.isEmpty)
        #expect(lifecycle.scanID == nil && !lifecycle.scanStarted && lifecycle.scanReply == nil && lifecycle.authorization.isEmpty)
        #expect(owned.pending.acquisition == nil && owned.pending.reader == nil && owned.pending.window == nil && owned.pending.closers.isEmpty)
        await #expect(throws: error) { try await acquisition.value }
        await #expect(throws: error) { try await reader.value }
        await #expect(throws: error) { try await window.value }
        await #expect(throws: error) { try await scanning.value }
        await closing.value
        if let resolution = condition.resolution {
            switch (try await authorization.value, resolution) {
            case (.poweredOff, .poweredOff), (.denied, .denied): break
            default: Issue.record("Authorization resolved to the wrong terminal state")
            }
        } else { await #expect(throws: error) { try await authorization.value } }
        var notices = owned.pending.notices.stream.makeAsyncIterator()
        _ = await notices.next()
        if case .some = await notices.next() { Issue.record("Retired notices did not finish") }
        #expect(!lifecycle.accepts(manager: manager) && !lifecycle.permits(peer))
        let replacement = NSObject(); lifecycle.manager = replacement
        #expect(lifecycle.accepts(manager: replacement) && !lifecycle.accepts(manager: manager))
        #expect(!lifecycle.permits(peer) && lifecycle.permits(NSObject()))
    }

    @Test(arguments: [false, true])
    func nextAttemptWaitsForDisconnectOrUsesNewManagerBarrier(noCallback: Bool) async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        let manager = NSObject(), peer = NSObject(), owned = OfflineOwnedConnection()
        lifecycle.manager = manager; lifecycle.discovered[UUID()] = peer; lifecycle.connection = owned; owned.closing = true
        let generation = UUID()
        let next = Task { @MainActor in
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<any BluetoothConnection, any Error>) in
                do { try lifecycle.enqueue(BluetoothPendingConnect(id: UUID(), generation: generation, continuation: c, cancelled: { false })) }
                catch { c.resume(throwing: error) }
            }
        }
        for _ in 0..<10000 { if lifecycle.waitingConnect != nil { break }; await Task.yield() }
        try #require(lifecycle.waitingConnect != nil)
        #expect(try lifecycle.acquireWaiting(manager: manager, peer: peer) == nil)
        #expect(lifecycle.waitingConnect?.generation == generation) // not busy, not consumed
        let acquired: BluetoothPendingConnect?
        if noCallback {
            _ = lifecycle.retire(BluetoothFailure.disconnected, preserveWaitingConnect: true)
            #expect(lifecycle.connection == nil && lifecycle.discovered.isEmpty && lifecycle.manager == nil)
            #expect(try lifecycle.acquireWaiting(manager: manager, peer: peer) == nil)
            let replacement = NSObject(); lifecycle.manager = replacement
            #expect(throws: BluetoothFailure.staleGeneration) { try lifecycle.acquireWaiting(manager: replacement, peer: peer) }
            acquired = try lifecycle.acquireWaiting(manager: replacement, peer: NSObject())
        } else {
            #expect(!lifecycle.disconnected(generation: UUID()))
            #expect(lifecycle.connection === owned)
            #expect(lifecycle.disconnected(generation: owned.generation))
            acquired = try lifecycle.acquireWaiting(manager: manager, peer: peer)
        }
        let ready = try #require(acquired)
        #expect(ready.generation == generation && lifecycle.waitingConnect == nil)
        ready.continuation.resume(throwing: BluetoothFailure.disconnected)
        await #expect(throws: BluetoothFailure.disconnected) { try await next.value }
    }

    @Test func cancellationOfConnectingRetiresSlotWithoutAnyOSCallback() async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        let owned = OfflineOwnedConnection(), manager = NSObject(), peer = NSObject()
        lifecycle.manager = manager; lifecycle.connection = owned; lifecycle.discovered[UUID()] = peer
        #expect(lifecycle.controllerChanged(.initializing) == nil)
        #expect(lifecycle.controllerChanged(.poweredOn) == nil)
        #expect(lifecycle.connection === owned && lifecycle.accepts(manager: manager))
        let acquisition = Task { @MainActor in try await withCheckedThrowingContinuation { owned.pending.acquisition = $0 } }
        for _ in 0..<10000 { if owned.pending.acquisition != nil { break }; await Task.yield() }
        try #require(owned.pending.acquisition != nil)
        _ = lifecycle.retire(CancellationError())
        await #expect(throws: CancellationError.self) { try await acquisition.value }
        #expect(lifecycle.manager == nil && lifecycle.connection == nil && lifecycle.discovered.isEmpty)
        #expect(!lifecycle.accepts(manager: manager) && !lifecycle.permits(peer))
    }
}
