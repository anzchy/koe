import Foundation
import Testing
import KoeSession

// The adapter reports discoveries as they arrive and stays active until the
// coordinator cancels it. Only the coordinator has a window timer.
private actor SessionFullWindowAdapter: ConnectionAdapter {
    nonisolated let kind = ConnectionAdapterKind.synthetic
    let results: [[AdvertisedCard]]
    private var radio: RadioAvailability
    private var permission: CheckedContinuation<RadioAvailability, any Error>?
    private var calls = 0
    private var pending: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var reports: [UUID: @Sendable (ConnectionScanEvent) -> Void] = [:]
    private var cancelled: Set<UUID> = []
    init(results: [[AdvertisedCard]], radio: RadioAvailability = .available) { self.results = results; self.radio = radio }
    func availability() -> RadioAvailability { radio }
    func waitForAuthorization() async throws -> RadioAvailability {
        try await withCheckedThrowingContinuation { permission = $0 }
    }
    func permissionPending() -> Bool { permission != nil }
    func authorize() { radio = .available; let c = permission; permission = nil; c?.resume(returning: .available) }
    func scan(window: Duration, generation: UUID, report: @escaping @Sendable (ConnectionScanEvent) -> Void) async throws {
        let index = calls; calls += 1
        reports[generation] = report
        report(.started(generation: generation))
        for card in results[min(index, results.count - 1)] { report(.discovered(generation: generation, card: card)) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { cancelled.insert(generation); continuation.resume(throwing: CancellationError()) }
                else { pending[generation] = continuation }
            }
        } onCancel: { Task { await self.cancel(generation) } }
    }
    private func cancel(_ generation: UUID) {
        cancelled.insert(generation)
        pending.removeValue(forKey: generation)?.resume(throwing: CancellationError())
    }
    func connect(to card: AdvertisedCard, generation: UUID) throws -> any SessionLink { throw ConnectionIssue.connectionFailed }
    func count() -> Int { calls }
    func ready() -> Bool { pending.count == 1 }
    func cancellationCount() -> Int { cancelled.count }
    func discoveryCallback(_ card: AdvertisedCard) throws -> @Sendable () -> Void {
        let (generation, report) = try #require(reports.first)
        return { report(.discovered(generation: generation, card: card)) }
    }
    func lateDiscovery(_ card: AdvertisedCard) {
        for (generation, report) in reports { report(.discovered(generation: generation, card: card)) }
    }
}

@Suite struct SessionScanBoundaryTests {
    @Test func obsoleteWindowCannotSupplementOrConflictWithTheNewWindow() async throws {
        let current = SessionEvidenceTests.card()
        let obsolete = AdvertisedCard(id: current.id, name: "Get-Obsolete", companyID: current.companyID,
                                      manufacturerData: current.manufacturerData)
        let clock = SessionManualClock(), adapter = SessionFullWindowAdapter(results: [[], [current]])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let discovering = Task { try await manager.discover() }; defer { discovering.cancel() }
        try await sessionEventually {
            let started = await adapter.ready()
            let deadlines = await clock.deadlines()
            return started && deadlines == [.seconds(15)]
        }
        let oldCallback = try await adapter.discoveryCallback(obsolete)
        await clock.advance(.seconds(15))
        try await sessionEventually {
            let calls = await adapter.count()
            let registered = await clock.deadlines().contains(.seconds(30))
            return calls == 2 && registered
        }
        oldCallback()
        await clock.advance(.seconds(15))
        #expect(try await discovering.value == [current])
        #expect(await manager.status() == .selectionRequired(count: 1))
        #expect(await adapter.count() == 2)
    }

    @Test func fullFifteenSecondWindowCandidatesRemainUsable() async throws {
        let card = SessionEvidenceTests.card()
        let clock = SessionManualClock(), adapter = SessionFullWindowAdapter(results: [[]])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let discovering = Task { try await manager.discover() }; defer { discovering.cancel() }
        try await sessionEventually {
            let started = await adapter.ready()
            let deadlines = await clock.deadlines()
            return started && deadlines == [.seconds(15)]
        }
        await clock.advance(.seconds(14))
        #expect(await manager.status() == .scanning(attempt: 1))
        let discovered = try await adapter.discoveryCallback(card)
        // At exactly t=15, a discovery already delivered to the collector is
        // usable regardless of adapter return/cancellation task scheduling.
        await clock.advance(.seconds(1), beforeWaking: discovered)
        #expect(try await discovering.value == [card])
        #expect(await adapter.count() == 1)
        #expect(await clock.now() == .seconds(15))
        try await sessionEventually { await adapter.cancellationCount() == 1 }
        await adapter.lateDiscovery(SessionEvidenceTests.card())
        #expect(await manager.status() == .selectionRequired(count: 1))
    }

    @Test func hungInitializationHasFifteenSecondCutoffAndIgnoresLateCallback() async throws {
        let clock = SessionManualClock(), adapter = SessionSyntheticAdapter(scans: [.held, .cards([])])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let discovering = Task { try await manager.discover() }; defer { discovering.cancel() }
        try await sessionEventually {
            let calls = await adapter.scanWindows().count
            let registered = await clock.deadlines() == [.seconds(15)]
            return calls == 1 && registered
        }
        let obsolete = try #require(await adapter.scanGenerations().first)
        await clock.advance(.seconds(15))
        await #expect(throws: ConnectionIssue.noDevice) { try await discovering.value }
        #expect(await clock.now() == .seconds(15))
        #expect(await adapter.scanWindows() == [.seconds(15), .seconds(15)])
        await adapter.finishScan(obsolete, cards: [SessionEvidenceTests.card()])
        #expect(await manager.status() == .failed(.noDevice))
        await #expect(throws: SessionFailure.unavailable) { try await manager.currentSession() }
    }

    @Test func fullEmptyWindowsRescanExactlyOnceAndReportNoDevice() async throws {
        let clock = SessionManualClock(), adapter = SessionFullWindowAdapter(results: [[], []])
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let discovering = Task { try await manager.discover() }; defer { discovering.cancel() }
        for attempt in 1...2 {
            try await sessionEventually {
                let calls = await adapter.count()
                let deadline = await clock.deadlines().contains(.seconds(attempt * 15))
                return calls == attempt && deadline
            }
            await clock.advance(.seconds(15))
        }
        await #expect(throws: ConnectionIssue.noDevice) { try await discovering.value }
        #expect(await adapter.count() == 2)
        #expect(await clock.now() == .seconds(30))
        try await sessionEventually { await adapter.cancellationCount() == 2 }
        #expect(await manager.status() == .failed(.noDevice))
    }

    @Test func permissionWaitingDoesNotSpendAnyOfTheFullWindow() async throws {
        let card = SessionEvidenceTests.card()
        let clock = SessionManualClock(), adapter = SessionFullWindowAdapter(results: [[card]], radio: .authorizationPending)
        let manager = try SessionCoordinator(adapter: adapter, clock: clock)
        let discovering = Task { try await manager.discover() }; defer { discovering.cancel() }
        try await sessionEventually { await adapter.permissionPending() }
        await clock.advance(.seconds(1000))
        #expect(await clock.deadlines().isEmpty)
        #expect(await adapter.count() == 0)
        await adapter.authorize()
        try await sessionEventually {
            let started = await adapter.ready()
            let deadlines = await clock.deadlines()
            return started && deadlines == [.seconds(1015)]
        }
        await clock.advance(.seconds(14))
        #expect(await manager.status() == .scanning(attempt: 1))
        await clock.advance(.seconds(1))
        #expect(try await discovering.value == [card])
        #expect(await clock.now() == .seconds(1015))
        #expect(await adapter.count() == 1)
    }
}
