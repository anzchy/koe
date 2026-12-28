import Foundation
import Testing
import KoeSession
import KoeTransport

@Suite struct SessionLifecycleTests {
    @Test func radioFailuresAreDistinctAndNeverScan() async throws {
        for (radio,issue) in [(RadioAvailability.poweredOff,ConnectionIssue.bluetoothOff),(.denied,.permissionDenied)] {
            let adapter = SessionSyntheticAdapter(radio: radio)
            let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
            await #expect(throws: issue) { try await manager.discover() }
            #expect(await adapter.scanWindows().isEmpty)
            #expect(await manager.status() == .failed(issue))
        }
    }
    @Test func noDeviceRescansOnlyOnceWithFifteenSecondWindow() async throws {
        let adapter = SessionSyntheticAdapter(scans: [.cards([]),.cards([]),.cards([SessionEvidenceTests.card()])])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        await #expect(throws: ConnectionIssue.noDevice) { try await manager.discover() }
        #expect(await adapter.scanWindows() == [.seconds(15),.seconds(15)])
        #expect(await adapter.connectCount() == 0)
    }
    @Test func explicitSelectionIsRequiredForMultipleCandidates() async throws {
        let first = SessionEvidenceTests.card(), second = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([first,second])])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        #expect(try await manager.discover().count == 2)
        await #expect(throws: ConnectionIssue.ambiguousCandidates) { try await manager.connect(keys: sessionSyntheticKeys()) }
        #expect(await adapter.connectCount() == 0)
        let ready = try await manager.connect(to: second.id, keys: sessionSyntheticKeys())
        #expect(ready.identity == .verifiedSerial("SYNTHETIC-01"))
        await manager.disconnect()
    }
    @Test func invalidSelectionAndMissingCredentialDoNotConnect() async throws {
        let adapter = SessionSyntheticAdapter()
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover()
        await #expect(throws: ConnectionIssue.invalidSelection) { try await manager.connect(to: UUID(), keys: sessionSyntheticKeys()) }
        await #expect(throws: ConnectionIssue.missingCredential) { try await manager.connect(keys: nil) }
        #expect(await adapter.connectCount() == 0)
    }
    @Test func connectionFailuresRetryOnlyTwiceAndCanSucceedOnThird() async throws {
        let adapter = SessionSyntheticAdapter(connections: [.failure,.failure,.success(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover()
        _ = try await manager.connect(keys: sessionSyntheticKeys())
        #expect(await adapter.connectCount() == 3)
        await manager.disconnect()
        let failed = SessionSyntheticAdapter(connections: [.failure,.failure,.failure,.success(SessionSyntheticPlan())])
        let other = try SessionCoordinator(adapter: failed, clock: SessionManualClock())
        _ = try await other.discover()
        await #expect(throws: ConnectionIssue.connectionFailed) { try await other.connect(keys: sessionSyntheticKeys()) }
        #expect(await failed.connectCount() == 3)
    }
    @Test func badCredentialInvalidReplyAndUnconfirmedAuthenticationNeverReconnect() async throws {
        var rejected = SessionSyntheticPlan(); rejected.rejectCredential = true
        var invalid = SessionSyntheticPlan(); invalid.invalidCompletion = true
        var unknown = SessionSyntheticPlan(); unknown.authOutcome = .unknown
        var notSent = SessionSyntheticPlan(); notSent.authOutcome = .notSent
        for (plan,issue) in [(rejected,ConnectionIssue.authenticationRejected),(invalid,.invalidReply),(unknown,.sendUnknown),(notSent,.authenticationNotSent)] {
            let adapter = SessionSyntheticAdapter(connections: [.success(plan),.success(SessionSyntheticPlan())])
            let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
            _ = try await manager.discover()
            await #expect(throws: issue) { try await manager.connect(keys: sessionSyntheticKeys()) }
            #expect(await adapter.connectCount() == 1)
            let link = try #require(await adapter.allLinks().first)
            #expect(await link.closeCount() >= 1)
            #expect(await link.capturedControlWrites().isEmpty)
            await #expect(throws: SessionFailure.unavailable) { try await manager.currentSession() }
        }
    }
    @Test func firmwareAndInformationIdentityMismatchNeverBecomeReady() async throws {
        var plan = SessionSyntheticPlan(); plan.informationConflict = true
        let adapter = SessionSyntheticAdapter(connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover()
        await #expect(throws: ConnectionIssue.identityConflict) { try await manager.connect(keys: sessionSyntheticKeys()) }
        let link = try #require(await adapter.allLinks().first)
        #expect(await link.logicalAuthenticationWrites().count == 1)
        #expect(await link.closeCount() >= 1)
        let wrong = SessionEvidenceTests.card(version: [2,7])
        let otherAdapter = SessionSyntheticAdapter(scans: [.cards([wrong])])
        let other = try SessionCoordinator(adapter: otherAdapter, clock: SessionManualClock())
        _ = try await other.discover()
        await #expect(throws: ConnectionIssue.unverifiedFirmware) { try await other.connect(keys: sessionSyntheticKeys()) }
        #expect(await otherAdapter.connectCount() == 0)
    }
    @Test func reconnectChecksVerifiedSerialBeforeProofAndDoesNotChangePinnedCard() async throws {
        let card = SessionEvidenceTests.card()
        var different = SessionSyntheticPlan(); different.serial = "SYNTHETIC-02"
        let adapter = SessionSyntheticAdapter(scans: [.cards([card]),.cards([card])],
            connections: [.success(SessionSyntheticPlan()),.success(different)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let first = try await manager.connect(keys: sessionSyntheticKeys())
        await manager.disconnect(); _ = try await manager.discover()
        await #expect(throws: ConnectionIssue.identityChanged) { try await manager.connect(keys: sessionSyntheticKeys()) }
        let second = try #require(await adapter.allLinks().last)
        #expect(await second.logicalAuthenticationWrites().map { $0.first! } == [1,2])
        #expect(await second.closeCount() >= 1)
        await #expect(throws: SessionFailure.unavailable) { try await manager.verify(first) }
    }
    @Test func legacyWeakIdentityIsSyntheticOnlyAndDoesNotUsePlatformToken() async throws {
        let old = SessionEvidenceTests.card(version: [1,8], reserved: 2)
        let renamedPlatformToken = AdvertisedCard(id: UUID(), name: old.name, companyID: old.companyID, manufacturerData: old.manufacturerData)
        let adapter = SessionSyntheticAdapter(scans: [.cards([old]),.cards([renamedPlatformToken])],
            connections: [.success(SessionSyntheticPlan()),.success(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let first = try await manager.connect(keys: nil)
        #expect(first.identity == .weakAdvertisement(manufacturerPrefix: SessionEvidenceTests.prefix, name: "Get-Synthetic"))
        await #expect(throws: ConnectionIssue.weakIdentityNotPermitted) { try await manager.verifiedSession() }
        await manager.disconnect(); _ = try await manager.discover(); let second = try await manager.connect(keys: nil)
        #expect(first.identity == second.identity)
        #expect(first.generation != second.generation)
        #expect(await adapter.allLinks().count == 2)
        for link in await adapter.allLinks() { #expect(await link.logicalAuthenticationWrites().isEmpty) }
        await manager.disconnect()
        let actual = SessionSyntheticAdapter(kind: .device, scans: [.cards([old])])
        let blocked = try SessionCoordinator(adapter: actual, clock: SessionManualClock())
        _ = try await blocked.discover()
        await #expect(throws: ConnectionIssue.unverifiedFirmware) { try await blocked.connect(keys: nil) }
        #expect(await actual.connectCount() == 0)
    }
    @Test func malformedOrStaleAuthenticationPacketStopsWithoutFurtherMessages() async throws {
        var stale = SessionSyntheticPlan(); stale.replyGeneration = UUID()
        let adapter = SessionSyntheticAdapter(connections: [.success(stale)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover()
        await #expect(throws: ConnectionIssue.staleReply) { try await manager.connect(keys: sessionSyntheticKeys()) }
        let link = try #require(await adapter.allLinks().first)
        #expect(await link.logicalAuthenticationWrites().count == 1)
        #expect(await link.closeCount() >= 1)
    }
    @Test func forbiddenCommandsDoNotReachWireAndKnownSendTokenCannotReplay() async throws {
        let adapter = SessionSyntheticAdapter(); let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
        for command: UInt16 in [0x0041,0x0044,0x0146,0x0145] {
            await #expect(throws: TransportFailure.forbiddenCommand) { try await manager.sendReadOnly(id: UUID(), command: command, session: ready) }
        }
        let link = try #require(await adapter.allLinks().first)
        #expect(await link.capturedControlWrites().isEmpty)
        let token = UUID()
        #expect(try await manager.sendReadOnly(id: token, command: 0x42, session: ready) == .sent)
        await #expect(throws: ConnectionIssue.alreadyAttempted) { try await manager.sendReadOnly(id: token, command: 0x42, session: ready) }
        #expect(await link.capturedControlWrites().count == 1)
        await manager.disconnect()
    }
    @Test func unknownOrThrowingSendSealsSessionAndNeverAutoRetries() async throws {
        for throwing in [false,true] {
            var plan = SessionSyntheticPlan(); plan.controlOutcome = .unknown; plan.controlThrows = throwing
            let adapter = SessionSyntheticAdapter(connections: [.success(plan)])
            let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
            _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
            #expect(try await manager.sendReadOnly(id: UUID(), command: 0x42, session: ready) == .unknown)
            await #expect(throws: SessionFailure.unavailable) { try await manager.sendReadOnly(id: UUID(), command: 0x42, session: ready) }
            #expect(await adapter.connectCount() == 1)
            let link = try #require(await adapter.allLinks().first)
            #expect(await link.capturedControlWrites().count == 1)
            #expect(await link.closeCount() >= 1)
        }
    }
}

@Suite struct SessionBoundaryTests {
    @Test func wrongSuppliedCredentialIsRejectedWithoutRetry() async throws {
        let adapter = SessionSyntheticAdapter()
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover()
        let wrong = try SessionKeyMaterial(device: Data(repeating: 0x33, count: 16), transport: Data(repeating: 0x22, count: 16))
        await #expect(throws: ConnectionIssue.authenticationRejected) { try await manager.connect(keys: wrong) }
        #expect(await adapter.connectCount() == 1)
        let link = try #require(await adapter.allLinks().first)
        #expect(await link.closeCount() >= 1)
        #expect(await link.capturedControlWrites().isEmpty)
    }
    @Test func invalidChallengeAndMissingSerialStopBeforeProof() async throws {
        var invalid = SessionSyntheticPlan(); invalid.challengeOverride = Data([0xc2,2,0]) + Data(repeating: 0, count: 13)
        var missing = SessionSyntheticPlan(); missing.serialOverride = Data([0x82]) + Data(repeating: 0, count: 15)
        for (plan,issue,count) in [(invalid,ConnectionIssue.invalidReply,3),(missing,.missingSerial,2)] {
            let adapter = SessionSyntheticAdapter(connections: [.success(plan)])
            let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
            _ = try await manager.discover()
            await #expect(throws: issue) { try await manager.connect(keys: sessionSyntheticKeys()) }
            #expect(await adapter.connectCount() == 1)
            let link = try #require(await adapter.allLinks().first)
            #expect(await link.logicalAuthenticationWrites().count == count)
            #expect(await link.closeCount() >= 1)
        }
    }
    @Test func explicitNotSentIsNotAutomaticallyRetriedAndAllowsOnlyCallerRetry() async throws {
        var plan = SessionSyntheticPlan(); plan.controlOutcome = .notSent
        let adapter = SessionSyntheticAdapter(connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
        let id = UUID()
        #expect(try await manager.sendReadOnly(id: id, command: 0x42, session: ready) == .notSent)
        let link = try #require(await adapter.allLinks().first)
        #expect(await link.capturedControlWrites().count == 1)
        #expect(try await manager.sendReadOnly(id: id, command: 0x42, session: ready) == .notSent)
        #expect(await link.capturedControlWrites().count == 2)
        #expect(await adapter.connectCount() == 1)
        await manager.disconnect()
    }
    @Test func statusStreamHasLifecycleWithoutExposingCredentialOrSerial() async throws {
        let adapter = SessionSyntheticAdapter(), manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        let stream = await manager.states()
        let reading = Task { () -> [ConnectionStatus] in
            var values: [ConnectionStatus] = []
            for await state in stream { values.append(state); if state == .disconnected { break } }
            return values
        }
        defer { reading.cancel() }
        _ = try await manager.discover(); _ = try await manager.connect(keys: sessionSyntheticKeys()); await manager.disconnect()
        let values = await reading.value
        for state in [ConnectionStatus.idle,.scanning(attempt: 1),.selectionRequired(count: 1),.connecting(attempt: 1),.authenticating,.ready,.disconnected] {
            #expect(values.contains(state))
        }
    }
    @Test func noticeGenerationAndVerifiedSessionChecksRemainBound() async throws {
        let card = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([card]),.cards([card])],
            connections: [.success(SessionSyntheticPlan()),.success(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let old = try await manager.connect(keys: sessionSyntheticKeys())
        await manager.disconnect(); _ = try await manager.discover(); let current = try await manager.connect(keys: sessionSyntheticKeys())
        #expect(try await manager.verifiedSession() == current)
        await #expect(throws: SessionFailure.staleSession) { try await manager.verify(old) }
        let live = try #require(await adapter.allLinks().last)
        await live.emit(.disconnected, generation: old.generation)
        for _ in 0..<20 { await Task.yield() }
        #expect(try await manager.currentSession() == current)
        await live.emit(.disconnected)
        try await sessionEventually { await manager.status() == .failed(.interrupted) }
        await #expect(throws: SessionFailure.unavailable) { try await manager.currentSession() }
        #expect(await live.closeCount() >= 1)
    }
    @Test func legacyFallbackRequiresNameAndUsesMissingInformationHonestly() async throws {
        let old = SessionEvidenceTests.card(version: [1,8], reserved: 2)
        var plan = SessionSyntheticPlan(); plan.legacyMissingInformation = true
        let adapter = SessionSyntheticAdapter(scans: [.cards([old])],connections: [.success(plan)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let ready = try await manager.connect(keys: nil)
        #expect(ready.firmware.deviceInformationVersion == "unavailable-synthetic")
        await #expect(throws: ConnectionIssue.weakIdentityNotPermitted) { try await manager.verifiedSession() }
        await manager.disconnect()
        let nameless = SessionEvidenceTests.card(version: [1,8], reserved: 2, name: nil)
        let missing = SessionSyntheticAdapter(scans: [.cards([nameless])],connections: [.success(plan)])
        let blocked = try SessionCoordinator(adapter: missing, clock: SessionManualClock())
        _ = try await blocked.discover()
        await #expect(throws: ConnectionIssue.weakIdentityNotPermitted) { try await blocked.connect(keys: nil) }
    }
}

@Suite struct SessionReconnectBoundaryTests {
    @Test func verifiedSerialSurvivesPlatformTokenChangeButOldSessionDoesNot() async throws {
        let first = SessionEvidenceTests.card(), second = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([first]),.cards([second])],
            connections: [.success(SessionSyntheticPlan()),.success(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let old = try await manager.connect(keys: sessionSyntheticKeys())
        await manager.disconnect(); _ = try await manager.discover(); let current = try await manager.connect(to: second.id, keys: sessionSyntheticKeys())
        #expect(current.identity == old.identity)
        #expect(current.generation != old.generation)
        await #expect(throws: SessionFailure.staleSession) { try await manager.sendReadOnly(id: UUID(), command: 0x42, session: old) }
        let link = try #require(await adapter.allLinks().last)
        #expect(await link.capturedControlWrites().isEmpty)
        await manager.disconnect()
    }
    @Test func unknownAttemptTokenCannotBeReplayedAfterManualReconnect() async throws {
        var uncertain = SessionSyntheticPlan(); uncertain.controlOutcome = .unknown
        let card = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([card]),.cards([card])],
            connections: [.success(uncertain),.success(SessionSyntheticPlan())])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let before = try await manager.connect(keys: sessionSyntheticKeys())
        let request = UUID()
        #expect(try await manager.sendReadOnly(id: request, command: 0x42, session: before) == .unknown)
        #expect(await adapter.connectCount() == 1)
        _ = try await manager.discover(); let current = try await manager.connect(keys: sessionSyntheticKeys())
        await #expect(throws: ConnectionIssue.alreadyAttempted) { try await manager.sendReadOnly(id: request, command: 0x42, session: current) }
        let link = try #require(await adapter.allLinks().last)
        #expect(await link.capturedControlWrites().isEmpty)
        await manager.disconnect()
    }
    @Test func permissionLossNoticeInvalidatesReadyAndNoFurtherQueriesReachWire() async throws {
        let adapter = SessionSyntheticAdapter(), manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
        let link = try #require(await adapter.allLinks().first)
        await link.emit(.permissionLost)
        try await sessionEventually { await manager.status() == .failed(.permissionDenied) }
        await #expect(throws: SessionFailure.unavailable) { try await manager.sendReadOnly(id: UUID(), command: 0x42, session: ready) }
        #expect(await link.capturedControlWrites().isEmpty)
        try await sessionEventually { await link.closeCount() >= 1 }
    }
}

@Suite struct SessionReadyIsolationTests {
    @Test func discoveryCannotSilentlyTearDownAnEstablishedSession() async throws {
        let adapter = SessionSyntheticAdapter(), manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        _ = try await manager.discover(); let ready = try await manager.connect(keys: sessionSyntheticKeys())
        let link = try #require(await adapter.allLinks().first)
        await #expect(throws: ConnectionIssue.busy) { try await manager.discover() }
        #expect(try await manager.currentSession() == ready)
        #expect(await adapter.scanWindows().count == 1)
        #expect(await link.closeCount() == 0)
        await manager.disconnect()
    }
}
