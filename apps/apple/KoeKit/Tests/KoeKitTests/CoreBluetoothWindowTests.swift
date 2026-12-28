import Foundation
import Testing
import KoeProtocol
@testable import KoeTransport

@Suite struct CoreBluetoothWindowTests {
    @Test func knownPushesAreNotListResponsesAndMayBeFragmentedOrCoalesced() throws {
        let generation = UUID()
        var window = try BluetoothReadWindow(generation: generation, command: 0x43, body: Data([1,0,0,0,5,0,0,0]))
        let first = try Frame(command: 0x0140, body: Data([7])).encoded()
        let second = try Frame(command: 0x0150, body: Data([1,2,3])).encoded()
        let list = try Frame(command: 0x43, body: Data("1,a,20260101000000,73;".utf8)).encoded()
        try window.append(BluetoothPacket(generation: generation, bytes: first.prefix(5)))
        try window.append(BluetoothPacket(generation: generation, bytes: Data(first.dropFirst(5)) + list + second))
        #expect(try window.finish(windowEnded: true) == [list])
    }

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

@Suite struct CoreBluetoothPushTests {
    @Test(arguments: [1, 4, 8, 11])
    func idlePushCanCrossRequestBoundaryWithoutBecomingAResponse(split: Int) throws {
        let generation = UUID(), body = Data([1,0,0,0,5,0,0,0])
        var receiver = BluetoothControlReceiver(generation: generation)
        let first = try Frame(command: 0x0140, body: Data([1,2,3])).encoded()
        let second = try Frame(command: 0x0150, body: Data([4])).encoded()
        try receiver.append(BluetoothPacket(generation: generation, bytes: first.prefix(split)))
        try receiver.beginWindow(command: 0x43, body: body)
        let list = try Frame(command: 0x43, body: Data("1,a,20260101000000,73;".utf8)).encoded()
        try receiver.append(BluetoothPacket(generation: generation, bytes: Data(first.dropFirst(split)) + second + list))
        #expect(try receiver.finishWindow(windowEnded: true) == [list])
        try receiver.append(BluetoothPacket(generation: generation, bytes: second)) // outside the ended window
        try receiver.finishStream()
    }
    @Test func idleKnownPushesDoNotProveAListOrConsumeAResponseSlot() throws {
        let generation = UUID()
        var receiver = BluetoothControlReceiver(generation: generation)
        for command: UInt16 in [0x0140, 0x0150] {
            try receiver.append(BluetoothPacket(generation: generation, bytes: Frame(command: command).encoded()))
        }
        try receiver.finishStream()
        try receiver.beginWindow(command: 0x42, body: Data())
        #expect(throws: ProtocolFailure.timeout) { try receiver.finishWindow(windowEnded: true) }
        #expect(throws: ProtocolFailure.timeout) {
            try receiver.append(BluetoothPacket(generation: generation, bytes: Frame(command: 0x42).encoded()))
        }
    }
    @Test(arguments: [UInt16(0x0545), 0x0543, 0x0044, 0x0045, 0x0046, 0x0047, 0x0043, 0x0050, 0x9999], [false, true])
    func onlyTwoExactPushCommandsAreIgnored(command: UInt16, active: Bool) throws {
        let generation = UUID()
        var receiver = BluetoothControlReceiver(generation: generation)
        if active { try receiver.beginWindow(command: 0x42, body: Data()) }
        let good = try Frame(command: 0x0140).encoded()
        try receiver.append(BluetoothPacket(generation: generation, bytes: good))
        #expect(throws: BluetoothFailure.unexpectedResponse) {
            try receiver.append(BluetoothPacket(generation: generation, bytes: Frame(command: command).encoded()))
        }
        #expect(throws: BluetoothFailure.unexpectedResponse) { try receiver.finishStream() }
    }
    @Test(arguments: [false, true])
    func knownPushStillRequiresCRCDeclaredLengthAndMatchingPhysicalEpoch(active: Bool) throws {
        let generation = UUID()
        func receiver() throws -> BluetoothControlReceiver {
            var r = BluetoothControlReceiver(generation: generation)
            if active { try r.beginWindow(command: 0x42, body: Data()) }; return r
        }
        var damaged = try Frame(command: 0x0140, body: Data([7])).encoded(); damaged[8] ^= 1
        var crc = try receiver()
        #expect(throws: ProtocolFailure.badCRC) { try crc.append(BluetoothPacket(generation: generation, bytes: damaged)) }
        #expect(throws: ProtocolFailure.badCRC) { try crc.finishStream() }
        var truncated = try receiver()
        try truncated.append(BluetoothPacket(generation: generation, bytes: Frame(command: 0x0150).encoded().dropLast()))
        #expect(throws: ProtocolFailure.truncated) { try truncated.finishStream() }
        var oversized = try receiver()
        #expect(throws: ProtocolFailure.oversizedBody) {
            try oversized.append(BluetoothPacket(generation: generation, bytes: Data([0xfc,0xfc,0xfc,0xfc,0x40,1,1,32])))
        }
        var stale = try receiver()
        #expect(throws: BluetoothFailure.staleGeneration) {
            try stale.append(BluetoothPacket(generation: UUID(), bytes: Frame(command: 0x0140).encoded()))
        }
    }
    @Test func ignoredPushesRemainInsideFrameAndBodyBudgets() throws {
        let generation = UUID()
        var count = BluetoothControlReceiver(generation: generation)
        let packet = BluetoothPacket(generation: generation, bytes: try Frame(command: 0x0140).encoded())
        for _ in 0..<16 { try count.append(packet) }
        try count.finishStream()
        #expect(throws: BluetoothFailure.responseLimit) { try count.append(packet) }
        var body = BluetoothControlReceiver(generation: generation)
        let large = BluetoothPacket(generation: generation, bytes: try Frame(command: 0x0150, body: Data(repeating: 0, count: 8192)).encoded())
        for _ in 0..<4 { try body.append(large) }
        try body.finishStream()
        #expect(throws: BluetoothFailure.responseLimit) { try body.append(large) }
    }
}

// Registration is acknowledged by an explicit continuation, never a yield count.
@MainActor private final class GuardDiagnosticRegistration {
    var request: BluetoothPendingConnect?
    private var ready: CheckedContinuation<Void, Never>?
    func install(_ value: BluetoothPendingConnect) { request = value; ready?.resume(); ready = nil }
    func wait() async { if request == nil { await withCheckedContinuation { ready = $0 } } }
}
@MainActor private func guardDiagnosticPending(generation: UUID, token: UUID?) async throws -> (BluetoothPendingConnect, Task<any BluetoothConnection, any Error>) {
    let registered = GuardDiagnosticRegistration()
    let task = Task<any BluetoothConnection, any Error> { @MainActor in
        try await withCheckedThrowingContinuation { continuation in
            registered.install(BluetoothPendingConnect(id: UUID(), generation: generation, continuation: continuation,
                cancelled: { false }, diagnosticToken: token))
        }
    }
    await registered.wait()
    return (try #require(registered.request), task)
}
private actor LegacyGuardDiagnosticRadio: BluetoothRadio {
    private(set) var connects = 0
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) throws { throw BluetoothFailure.unavailable }
    func connect(id: UUID, generation: UUID) throws -> any BluetoothConnection { connects += 1; throw BluetoothFailure.unavailable }
}
private enum GuardDiagnosticPrivateError: Error { case associated(String) }

@Suite @MainActor struct CoreBluetoothGuardDiagnosticsTests {
    @Test func legacyRadioGetterDefaultsToNilWithoutConnecting() async {
        let radio = LegacyGuardDiagnosticRadio()
        #expect(await radio.connectionDiagnostic(for: UUID()) == nil)
        #expect(await radio.connects == 0)
    }

    @Test(arguments: [BluetoothConnectionDiagnostic.Reason.scanActive, .waiterPresent, .liveSlot])
    func actualEnqueueGuardKeepsBusyAndExposesItsSpecificReason(reason: BluetoothConnectionDiagnostic.Reason) async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        let generation = UUID(), token = lifecycle.connectDiagnostics.begin(generation: generation)
        let (request, task) = try await guardDiagnosticPending(generation: generation, token: token)
        var prior: (BluetoothPendingConnect, Task<any BluetoothConnection, any Error>)?
        switch reason {
        case .scanActive: lifecycle.scanID = UUID()
        case .waiterPresent:
            prior = try await guardDiagnosticPending(generation: UUID(), token: nil)
            lifecycle.waitingConnect = prior?.0
        default: lifecycle.connection = OfflineOwnedConnection()
        }
        // Existing safety semantics are a positive control, not the new RED.
        #expect(throws: BluetoothFailure.busy) { try lifecycle.enqueue(request) }
        let value = lifecycle.connectDiagnostics.snapshot(for: generation)
        #expect(value?.reason == reason)
        #expect(value?.stage == .enqueue)
        #expect(value?.errorCode == .busy)
        #expect(value?.connectSubmitted == false)
        lifecycle.waitingConnect = nil
        request.continuation.resume(throwing: BluetoothFailure.busy)
        await #expect(throws: BluetoothFailure.busy) { try await task.value }
        if let prior {
            prior.0.continuation.resume(throwing: BluetoothFailure.busy)
            await #expect(throws: BluetoothFailure.busy) { try await prior.1.value }
        }
    }

    @Test func quarantineCanRejectRepeatedRetrievedOldObjectsWithBoundDiagnosticsAndFreshPeerControl() async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        let oldManager = NSObject(), oldPeer = NSObject(), replacement = NSObject()
        lifecycle.manager = oldManager; lifecycle.discovered[UUID()] = oldPeer
        lifecycle.connection = OfflineOwnedConnection(); lifecycle.connection?.closing = true
        _ = lifecycle.retire(BluetoothFailure.disconnected, preserveWaitingConnect: true, diagnosticReason: .closeBarrierTimeout)
        lifecycle.manager = replacement
        #expect(!lifecycle.accepts(manager: oldManager) && !lifecycle.permits(oldPeer))
        // Three explicit operations model repeated retrieval of the same retired
        // object. This proves a sufficient path, never the live trigger.
        for _ in 0..<3 {
            let generation = UUID(), token = lifecycle.connectDiagnostics.begin(generation: generation)
            let (request, task) = try await guardDiagnosticPending(generation: generation, token: token)
            try lifecycle.enqueue(request)
            #expect(throws: BluetoothFailure.staleGeneration) { try lifecycle.acquireWaiting(manager: replacement, peer: oldPeer) }
            let value = lifecycle.connectDiagnostics.snapshot(for: generation)
            #expect(value?.reason == .quarantinedPeer)
            #expect(value?.errorCode == .staleGeneration)
            #expect(value?.connectSubmitted == false)
            #expect(value?.lastRetireReason == .closeBarrierTimeout)
            lifecycle.waitingConnect = nil // same existing driver catch boundary
            request.continuation.resume(throwing: BluetoothFailure.staleGeneration)
            await #expect(throws: BluetoothFailure.staleGeneration) { try await task.value }
        }
        let generation = UUID(), token = lifecycle.connectDiagnostics.begin(generation: generation)
        let (request, task) = try await guardDiagnosticPending(generation: generation, token: token)
        try lifecycle.enqueue(request)
        let acquired = try #require(try lifecycle.acquireWaiting(manager: replacement, peer: NSObject()))
        #expect(acquired.generation == generation && lifecycle.waitingConnect == nil)
        // Simulate only the submission marker, then a typed GATT failure. This
        // is a collector control, not a fabricated native connection attempt.
        lifecycle.connectDiagnostics.submitted(token)
        lifecycle.connectDiagnostics.failed(token, stage: .connectGATT, reason: .gattSubscription, error: BluetoothFailure.invalidGATT)
        #expect(lifecycle.connectDiagnostics.snapshot(for: generation)?.connectSubmitted == true)
        #expect(lifecycle.connectDiagnostics.snapshot(for: generation)?.errorCode == .invalidGATT)
        acquired.continuation.resume(throwing: BluetoothFailure.invalidGATT)
        await #expect(throws: BluetoothFailure.invalidGATT) { try await task.value }
    }

    @Test(arguments: [BluetoothControllerCondition.poweredOff, .unauthorized, .unsupported, .resetting])
    func controllerRetirementKeepsActualErrorAndClassifiesTheFailedPendingRequest(condition: BluetoothControllerCondition) async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        lifecycle.manager = NSObject()
        let generation = UUID(), token = lifecycle.connectDiagnostics.begin(generation: generation)
        let (request, task) = try await guardDiagnosticPending(generation: generation, token: token)
        try lifecycle.enqueue(request)
        let expected: (BluetoothConnectionDiagnostic.Reason, BluetoothConnectionDiagnostic.Code, BluetoothConnectionDiagnostic.RetireReason)
        switch condition {
        case .poweredOff: expected = (.controllerPoweredOff, .poweredOff, .controllerPoweredOff)
        case .unauthorized: expected = (.controllerDenied, .denied, .controllerDenied)
        case .unsupported: expected = (.controllerUnsupported, .denied, .controllerUnsupported)
        default: expected = (.controllerResetting, .unavailable, .controllerResetting)
        }
        _ = try #require(lifecycle.controllerChanged(condition))
        let value = lifecycle.connectDiagnostics.snapshot(for: generation)
        #expect(value?.stage == .controller)
        #expect(value?.reason == expected.0 && value?.errorCode == expected.1)
        #expect(value?.lastRetireReason == expected.2 && value?.connectSubmitted == false)
        let failure = try #require(condition.failure)
        await #expect(throws: failure) { try await task.value }
    }

    @Test func normalDisconnectAllowsSamePeerAndDoesNotInventRetirementOrFailure() async throws {
        let lifecycle = BluetoothDriverLifecycle<NSObject, NSObject, OfflineOwnedConnection>()
        let manager = NSObject(), peer = NSObject(), owned = OfflineOwnedConnection()
        lifecycle.manager = manager; lifecycle.discovered[UUID()] = peer; lifecycle.connection = owned
        #expect(lifecycle.disconnected(generation: owned.generation))
        let generation = UUID(), token = lifecycle.connectDiagnostics.begin(generation: generation)
        let (request, task) = try await guardDiagnosticPending(generation: generation, token: token)
        try lifecycle.enqueue(request)
        let acquired = try #require(try lifecycle.acquireWaiting(manager: manager, peer: peer))
        #expect(acquired.generation == generation && lifecycle.permits(peer))
        lifecycle.connectDiagnostics.succeeded(token)
        #expect(lifecycle.connectDiagnostics.snapshot(for: generation) == nil)
        acquired.continuation.resume(throwing: BluetoothFailure.disconnected)
        await #expect(throws: BluetoothFailure.disconnected) { try await task.value }
    }

    @Test func oldTokensCannotOverwriteNewFailureOrSuccessAndResetSealsCleanup() {
        let diagnostics = BluetoothConnectionDiagnostics(), oldGeneration = UUID(), generation = UUID()
        let old = diagnostics.begin(generation: oldGeneration), current = diagnostics.begin(generation: generation)
        diagnostics.failed(current, stage: .preflight, reason: .cancelled, error: CancellationError())
        diagnostics.submitted(old)
        diagnostics.failed(old, stage: .callback, reason: .nativeDisconnected, error: BluetoothFailure.disconnected)
        #expect(diagnostics.snapshot(for: oldGeneration) == nil)
        #expect(diagnostics.snapshot(for: generation)?.reason == .cancelled)
        #expect(diagnostics.snapshot(for: generation)?.errorCode == .cancelled)
        #expect(diagnostics.snapshot(for: generation)?.connectSubmitted == false)
        let successGeneration = UUID(), success = diagnostics.begin(generation: successGeneration)
        diagnostics.submitted(success); diagnostics.succeeded(success)
        diagnostics.failed(current, stage: .enqueue, reason: .waiterPresent, error: BluetoothFailure.busy)
        diagnostics.failed(success, stage: .callback, reason: .nativeDisconnected, error: BluetoothFailure.disconnected)
        #expect(diagnostics.snapshot(for: successGeneration) == nil)
        let resetGeneration = UUID(), reset = diagnostics.begin(generation: resetGeneration)
        diagnostics.reset()
        diagnostics.failed(reset, stage: .peerLookup, reason: .retrieveEmpty, error: BluetoothFailure.staleGeneration)
        #expect(diagnostics.snapshot(for: resetGeneration) == nil)
    }

    @Test(arguments: [false, true])
    func serializedCancellationReportsWhetherSubmissionAlreadyOccurred(submitted: Bool) {
        let diagnostics = BluetoothConnectionDiagnostics(), generation = UUID()
        let token = diagnostics.begin(generation: generation)
        // These are collector ordering controls, not native callback replays.
        // The driver serial queue establishes which boundary occurred first.
        if submitted { diagnostics.submitted(token) }
        diagnostics.failed(token, stage: .cancellation, reason: .cancelled, error: CancellationError())
        let value = diagnostics.snapshot(for: generation)
        #expect(value?.stage == .cancellation && value?.errorCode == .cancelled)
        #expect(value?.connectSubmitted == submitted)
        diagnostics.submitted(token) // sealed late bookkeeping cannot rewrite it
        #expect(diagnostics.snapshot(for: generation) == value)
    }

    @Test func unknownErrorIsFixedOtherAndEveryProtocolCategoryRemainsTyped() {
        let diagnostics = BluetoothConnectionDiagnostics(), generation = UUID()
        let token = diagnostics.begin(generation: generation)
        let sentinel = "RAW_ERROR_KEY_SERIAL_UUID_/private/secret-recording.wav"
        diagnostics.failed(token, stage: .callback, reason: .other, error: GuardDiagnosticPrivateError.associated(sentinel))
        let value = diagnostics.snapshot(for: generation)
        #expect(value?.errorCode == .other)
        #expect((value?.elapsedMilliseconds ?? -1) >= 0)
        #expect((value?.elapsedMilliseconds ?? 86_400_001) <= 86_400_000)
        let safe = value.map { $0.stage.rawValue + $0.reason.rawValue + $0.errorCode.rawValue + String($0.elapsedMilliseconds) } ?? ""
        #expect(!safe.contains(sentinel))
        let failures: [(ProtocolFailure, BluetoothConnectionDiagnostic.Code)] = [
            (.malformedFrame, .malformedFrame), (.oversizedBody, .oversizedBody), (.badCRC, .badCRC), (.truncated, .truncated),
            (.invalidList, .invalidList), (.unknownCount, .unknownCount), (.incompleteList, .incompleteList), (.timeout, .timeout)
        ]
        for (failure, code) in failures {
            let generation = UUID(), token = diagnostics.begin(generation: generation)
            diagnostics.failed(token, stage: .notification, reason: .invalidNotification, error: failure)
            #expect(diagnostics.snapshot(for: generation)?.errorCode == code)
        }
    }
}
