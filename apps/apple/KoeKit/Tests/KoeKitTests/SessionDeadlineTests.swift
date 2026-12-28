import Foundation
import Testing
import KoeSession

@Suite struct SessionDeadlineTests {
    @Test func permissionWaitConsumesNoScanBudgetAndRemainsCancellable() async throws {
        let clock = SessionManualClock()
        let adapter = SessionSyntheticAdapter(radio: .authorizationPending)
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let scanning = Task { try await manager.discover() }
        defer { scanning.cancel() }
        try await sessionEventually { await adapter.permissionPending() }
        await clock.advance(.seconds(1000))
        #expect(await manager.status() == .waitingForPermission)
        #expect(await adapter.scanWindows().isEmpty)
        #expect(await clock.deadlines().isEmpty)
        await adapter.authorize(.available)
        #expect(try await scanning.value.count == 1)
        #expect(await adapter.scanWindows() == [.seconds(15)])
        let pending = SessionSyntheticAdapter(radio: .authorizationPending)
        let cancelManager = try SessionCoordinator(adapter: pending, clock: clock)
        let task = Task { try await cancelManager.discover() }
        try await sessionEventually { await pending.permissionPending() }
        await cancelManager.disconnect()
        await #expect(throws: ConnectionIssue.cancelled) { try await task.value }
        await pending.authorize(.available)
        #expect(await cancelManager.status() == .disconnected)
        #expect(await pending.scanWindows().isEmpty)
    }
    @Test func scanHasTwoIndependentFifteenSecondDeadlines() async throws {
        let clock = SessionManualClock(), adapter = SessionSyntheticAdapter(scans: [.held,.held])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let task = Task { try await manager.discover() }; defer { task.cancel() }
        for attempt in 1...2 {
            let deadline = Duration.seconds(attempt*15)
            try await sessionEventually { await clock.deadlines().contains(deadline) }
            await clock.advance(.seconds(15))
        }
        await #expect(throws: ConnectionIssue.scanTimeout) { try await task.value }
        #expect(await adapter.scanWindows() == [.seconds(15),.seconds(15)])
        for generation in await adapter.scanGenerations() { await adapter.finishScan(generation, cards: [SessionEvidenceTests.card()]) }
        #expect(await manager.status() == .failed(.scanTimeout))
    }
    @Test func connectionTimeoutNeverWaitsForUncooperativeCallbackOrFourthAttempt() async throws {
        let clock = SessionManualClock()
        let adapter = SessionSyntheticAdapter(connections: [.held(SessionSyntheticPlan()),.held(SessionSyntheticPlan()),.held(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        _ = try await manager.discover()
        let task = Task { try await manager.connect(keys: sessionSyntheticKeys()) }; defer { task.cancel() }
        for attempt in 1...3 {
            let deadline = Duration.seconds(attempt*30)
            try await sessionEventually {
                let registered = await clock.deadlines().contains(deadline)
                let connected = await adapter.connectCount() == attempt
                return registered && connected
            }
            await clock.advance(.seconds(30))
        }
        await #expect(throws: ConnectionIssue.connectionTimeout) { try await task.value }
        #expect(await adapter.connectCount() == 3)
        await adapter.releaseHeldConnections()
        let links = await adapter.allLinks()
        for link in links { try await sessionEventually { await link.closeCount() >= 1 } }
        #expect(await manager.status() == .failed(.connectionTimeout))
    }
    @Test func explicitDisconnectAndLateConnectCannotOverwriteNewReadySession() async throws {
        let clock = SessionManualClock(), card = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([card]),.cards([card])],
            connections: [.held(SessionSyntheticPlan()),.success(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        _ = try await manager.discover()
        let obsolete = Task { try await manager.connect(keys: sessionSyntheticKeys()) }; defer { obsolete.cancel() }
        try await sessionEventually { await adapter.connectCount() == 1 }
        await manager.disconnect()
        await #expect(throws: ConnectionIssue.cancelled) { try await obsolete.value }
        _ = try await manager.discover(); let current = try await manager.connect(keys: sessionSyntheticKeys())
        await adapter.releaseHeldConnections()
        let old = try #require(await adapter.allLinks().first)
        try await sessionEventually { await old.closeCount() >= 1 }
        #expect(try await manager.currentSession() == current)
        await manager.disconnect()
    }
    @Test func authenticationTimeoutCannotBecomeReadyFromLateData() async throws {
        var plan = SessionSyntheticPlan(); plan.holdReads = true
        let clock = SessionManualClock(), adapter = SessionSyntheticAdapter(connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        _ = try await manager.discover()
        let task = Task { try await manager.connect(keys: sessionSyntheticKeys()) }; defer { task.cancel() }
        try await sessionEventually { await clock.deadlines().contains(.seconds(10)) }
        let link = try #require(await adapter.allLinks().first)
        try await sessionEventually { await link.hasHeldRead() }
        await clock.advance(.seconds(10))
        await #expect(throws: ConnectionIssue.authenticationTimeout) { try await task.value }
        await link.finishHeldRead()
        #expect(await link.logicalAuthenticationWrites().count == 1)
        #expect(await link.closeCount() >= 1)
        await #expect(throws: SessionFailure.unavailable) { try await manager.currentSession() }
    }
    @Test func concurrentRequestsAreBusyAndCallerCancellationInvalidatesGeneration() async throws {
        let adapter = SessionSyntheticAdapter(scans: [.held])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        let first = Task { try await manager.discover() }
        try await sessionEventually { await adapter.scanWindows().count == 1 }
        await #expect(throws: ConnectionIssue.busy) { try await manager.discover() }
        first.cancel()
        await #expect(throws: ConnectionIssue.cancelled) { try await first.value }
        for generation in await adapter.scanGenerations() { await adapter.finishScan(generation, cards: [SessionEvidenceTests.card()]) }
        #expect(await manager.status() == .failed(.cancelled))
    }
}

@Suite struct SessionSendCancellationTests {
    @Test func cancellationDuringUnknownWriteNeverRetriesOrRestoresOldReady() async throws {
        var plan = SessionSyntheticPlan(); plan.holdControl = true
        let adapter = SessionSyntheticAdapter(connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
        let writing = Task { try await manager.sendReadOnly(id: UUID(), command: 0x42, session: ready) }
        let link = try #require(await adapter.allLinks().first)
        try await sessionEventually { await link.hasHeldWrite() }
        writing.cancel()
        #expect(try await writing.value == .unknown)
        await link.finishHeldWrite()
        #expect(await link.capturedControlWrites().count == 1)
        #expect(await adapter.connectCount() == 1)
        await #expect(throws: SessionFailure.unavailable) { try await manager.currentSession() }
    }
}

@Suite struct SessionUncertainWriteDeadlineTests {
    @Test func writeTimeoutIsUnknownWithoutAutomaticReconnectOrResend() async throws {
        var plan = SessionSyntheticPlan(); plan.holdControl = true
        let clock = SessionManualClock(), adapter = SessionSyntheticAdapter(connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
        let writing = Task { try await manager.sendReadOnly(id: UUID(), command: 0x42, session: ready) }
        let link = try #require(await adapter.allLinks().first)
        try await sessionEventually { await link.hasHeldWrite() }
        try await sessionEventually { await clock.deadlines().contains(.seconds(10)) }
        await clock.advance(.seconds(10))
        #expect(try await writing.value == .unknown)
        await link.finishHeldWrite()
        #expect(await adapter.connectCount() == 1)
        #expect(await link.capturedControlWrites().count == 1)
        #expect(await manager.status() == .failed(.sendUnknown))
        await #expect(throws: SessionFailure.unavailable) { try await manager.currentSession() }
    }
}

@Suite struct SessionInterruptedAuthenticationTests {
    @Test func linkLossDuringAuthenticationIsInterruptionNotUserCancellation() async throws {
        var plan = SessionSyntheticPlan(); plan.holdReads = true
        let adapter = SessionSyntheticAdapter(connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover()
        let opening = Task { try await manager.connect(keys: sessionSyntheticKeys()) }
        defer { opening.cancel() }
        try await sessionEventually { await adapter.allLinks().count == 1 }
        let link = try #require(await adapter.allLinks().first)
        try await sessionEventually { await link.hasHeldRead() }
        await link.emit(.disconnected)
        await #expect(throws: ConnectionIssue.interrupted) { try await opening.value }
        await link.finishHeldRead()
        #expect(await manager.status() == .failed(.interrupted))
        #expect(await link.logicalAuthenticationWrites().count == 1)
    }
}
