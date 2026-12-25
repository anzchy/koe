import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport
@testable import KoeProbeCore

protocol NativeCaptureTestClock: ProbeSubmissionTimeSource {
    func advance(_ delta: Duration) async
    func markSubmission(_ moment: ContinuousClock.Instant) async
}
extension ProbeBatchClock: NativeCaptureTestClock {}
actor CaptureProgress {
    var bytes: UInt64 = 0
    func receive(_ event: ProbeBatchEvent) { if case .progress(let value) = event { bytes = value.progress.receivedBytes } }
    func received() -> UInt64 { bytes }
}
@Suite struct ProbeTimingCaptureTests {
    @Test func realRuntimeRequestClockExcludesEightSecondConnectionAndTwoSecondAuthentication() async throws {
        let clock = ProbeBatchClock(), progress = CaptureProgress()
        let radio = NativeRuntimeRadio(clock: clock, connectDelay: .seconds(8), authDelay: .seconds(2), manual: true)
        let runtime = try ProbeRuntime(radio: radio, clock: clock)
        let card = try #require(try await runtime.discover().first)
        try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        let baseline = try await runtime.refresh().snapshot
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let grant = try ProbeNativeDownloadAuthorization(snapshot: baseline, targets: baseline.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        let running = Task { try await runtime.runNativeBatch(grant) { await progress.receive($0) } }
        try await probeBatchEventually { await radio.manualPhysical() != nil }
        let physical = try #require(await radio.manualPhysical()), submitted = try #require(await radio.ledger.submissionTime())
        let payload = try SyntheticHex.decode(probeBatchContract().expected_hex)
        func word(_ value: Int) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: UInt32(value) >> ($0 * 8)) }) }
        let first = try Frame(command: 0x0345, body: word(30) + payload.prefix(30)).encoded()
        await clock.advance(.seconds(1))
        await physical.send(try Frame(command: 0x0245, body: word(73)).encoded() + first)
        try await probeBatchEventually { await progress.received() == 30 }
        await clock.advance(.milliseconds(500)); await physical.send(first)
        await clock.advance(.milliseconds(500))
        await physical.send(try Frame(command: 0x0345, body: word(73) + payload.dropFirst(30)).encoded())
        try await probeBatchEventually { await progress.received() == 73 }
        await clock.advance(.seconds(1)); await physical.send(try Frame(command: 0x0445, body: word(73)).encoded()); await physical.finishInput()
        let value = try await running.value
        #expect(value.state == .completed)
        let transfer = try #require(await runtime.nativeTransferTimings().first)
        #expect(transfer.requestBoundary == .commandSubmission)
        #expect(transfer.requestedAt == submitted)
        #expect(transfer.firstEffectiveByteAt.map { $0 - transfer.requestedAt } == .seconds(1))
        #expect(transfer.receivingBytesPerSecond == 73)
        #expect(transfer.requestToSavedBytesPerSecond == 73.0 / 3.0)
        #expect(transfer.effectiveBytes == 73)
        let report = await runtime.nativeTimingReport()
        #expect(report.transfers.first?.firstByteWait == .seconds(1))
        #expect(report.batch.rates.requestToSavedBytesPerSecond == 73.0 / 3.0)
        #expect(report.items.first?.rates.endToEndBytesPerSecond == value.endToEndBytesPerSecond)
        #expect(report.attemptItems.count == 1)
        for stage in report.stages {
            if case .attempt(let attempt) = stage.scope { #expect(report.attemptItems[attempt] != nil) }
        }
        for phase in ProbeTimingPhase.allCases { #expect(report.batch.observation(for: phase) != .notMeasured) }
        await runtime.disconnect()
    }
}

@Suite struct ProbeTimingPreparationCaptureTests {
    @Test(arguments: [false,true])
    func actualDiscoveryAndPermissionEntryAreMeasuredOrExplicitlyAbsent(waited: Bool) async throws {
        let clock = ProbeBatchClock()
        let radio = NativeRuntimeRadio(clock: clock, scanDelay: .seconds(3), permissionDelay: .seconds(5), permissionPending: waited)
        let runtime = try ProbeRuntime(radio: radio, clock: clock)
        let card = try #require(try await runtime.discover().first)
        try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        let baseline = try await runtime.refresh().snapshot
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let grant = try ProbeNativeDownloadAuthorization(snapshot: baseline, targets: baseline.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        let result = try await runtime.runNativeBatch(grant) { _ in }
        let raw = await runtime.nativeTimingIntervals()
        let discoveries = raw.filter { $0.phase == .discovery && $0.observation == .measured }
        #expect(discoveries.count == 1 && discoveries.first?.duration == .seconds(3))
        #expect(discoveries.first.map { $0.ended <= result.beganAt! } == true)
        let waits = raw.filter { $0.phase == .authorizationWait && $0.observation == .measured }
        #expect(waits.count == (waited ? 1 : 0))
        if waited { #expect(waits.first?.duration == .seconds(5)) }
        else { #expect(raw.contains { $0.phase == .authorizationWait && $0.observation == .notOccurred && $0.duration == nil }) }
        let report = await runtime.nativeTimingReport()
        #expect(report.batch.observation(for: .discovery) == .measured)
        #expect(report.batch.observation(for: .authorizationWait) == (waited ? .measured : .notOccurred))
        #expect(report.batch.rates.endToEndBytesPerSecond == result.endToEndBytesPerSecond)
        await runtime.disconnect()
    }
    @Test func newSelectionGenerationDoesNotImportTheOldDiscovery() async throws {
        let clock = ProbeBatchClock(), radio = NativeRuntimeRadio(clock: nil)
        let runtime = try ProbeRuntime(radio: radio, clock: clock)
        var previousDiscovery: Set<UUID> = []
        var generations: [UUID] = []
        for _ in 0..<2 {
            let card = try #require(try await runtime.discover().first)
            try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
            let baseline = try await runtime.refresh().snapshot; generations.append(baseline.session.generation)
            let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
            let grant = try ProbeNativeDownloadAuthorization(snapshot: baseline, targets: baseline.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
            _ = try await runtime.runNativeBatch(grant) { _ in }
            let discoveries = Set(await runtime.nativeTimingIntervals().filter { $0.phase == .discovery && $0.observation == .measured }.map(\.id))
            #expect(discoveries.count == 1 && discoveries.isDisjoint(with: previousDiscovery))
            previousDiscovery = discoveries
            await runtime.disconnect()
        }
        #expect(generations[0] != generations[1])
    }
}

@Suite struct ProbeTimingFailureHistoryCaptureTests {
    @Test func manualPauseAndFailedNativeConnectionSurviveReadOnlyRecovery() async throws {
        let clock = ProbeBatchClock(), radio = NativeRuntimeRadio(clock: clock, connectDelay: .seconds(1), authDelay: .seconds(1))
        let runtime = try ProbeRuntime(radio: radio, clock: clock)
        let card = try #require(try await runtime.discover().first)
        try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        let baseline = try await runtime.refresh().snapshot
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let grant = try ProbeNativeDownloadAuthorization(snapshot: baseline, targets: baseline.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
        await radio.ledger.setFault(.temporary)
        let first = try await runtime.runNativeBatch(grant) { _ in }
        let raw = await runtime.nativeTimingIntervals()
        let failed = raw.filter { $0.phase == .connection && $0.succeeded == false }
        #expect(failed.count == 1)
        #expect(first.reports.first?.outcome == .savedRetentionUnknown)
        let id = try #require(first.reports.first?.id)
        await clock.advance(.seconds(4))
        let recovered = try await runtime.controlNativeBatch(.recheck(id)) { _ in }
        let history = await runtime.nativeTimingIntervals()
        #expect(failed.allSatisfy { history.contains($0) })
        let pauses = history.filter { $0.phase == .manualPause && $0.observation == .measured }
        #expect(pauses.first?.duration == .seconds(4))
        #expect(await radio.ledger.counts().1 == 1)
        #expect(recovered.reports.first?.report.download == first.reports.first?.report.download)
        let lastRetentionEnd = recovered.endedAt
        await clock.advance(.seconds(7)) // post-final-audit UI acknowledgement, not transfer wall time
        let completed = try await runtime.controlNativeBatch(.resume) { _ in }
        #expect(completed.state == .completed)
        #expect(completed.endedAt == lastRetentionEnd)
        let report = await runtime.nativeTimingReport()
        #expect(report.batch.failedConnectionCount == 1)
        #expect(report.batch.observation(for: .manualPause) == .measured)
        #expect(report.items.first?.rates.endToEndBytesPerSecond != nil)
        #expect(report.batch.rates.endToEndBytesPerSecond == completed.endToEndBytesPerSecond)
        #expect(report.stageDurationsAreNotAdditive && report.endToEndIncludesManualPauses)
        await runtime.disconnect()
    }
}

@Suite struct ProbeTimingSubmissionMappingTests {
    @Test func delayedObserverMapsTheOriginalSubmissionInstantAndOpaqueClockDoesNotGuess() async throws {
        let clock = ProbeBatchClock(), recorder = ProbeTimingRecorder(clock: ProbeBatchClock())
        await clock.advance(.seconds(10))
        let moment = ContinuousClock.now; await clock.markSubmission(moment)
        await clock.advance(.seconds(100))
        let mapped = ProbeTimingRecorder(clock: clock)
        #expect(await mapped.submissionTime(at: moment) == .seconds(10))
        #expect(await recorder.submissionTime(at: moment) == nil) // a different clock has no mapping
        let opaque = ProbeTimingRecorder(clock: MonotonicDownloadClock())
        #expect(await opaque.submissionTime(at: moment) == nil)
    }
    @Test func anotherVerifiedCardCannotInheritEarlierDiscoveryOrSessionIntervals() async throws {
        let clock = ProbeBatchClock(), radio = NativeRuntimeRadio(clock: clock, connectDelay: .seconds(1), authDelay: .seconds(1), scanDelay: .seconds(3))
        var priorDiscoveries: Set<UUID> = [], identities: [IdentityEvidence] = []
        for round in 0..<2 {
            if round == 1 { await radio.ledger.setFault(.serial) }
            let runtime = try ProbeRuntime(radio: radio, clock: clock), began = await clock.elapsed()
            let card = try #require(try await runtime.discover().first)
            try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
            let snapshot = try await runtime.refresh().snapshot; identities.append(snapshot.session.identity)
            let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
            let grant = try ProbeNativeDownloadAuthorization(snapshot: snapshot, targets: snapshot.entries, outputDirectory: root, confirmedTargets: true, confirmedOutput: true)
            let value = try await runtime.runNativeBatch(grant) { _ in }
            #expect(value.state == .completed)
            let raw = await runtime.nativeTimingIntervals()
            let discovery = raw.filter { $0.phase == .discovery && $0.observation == .measured }
            #expect(discovery.count == 1 && discovery.allSatisfy { $0.began >= began })
            let ids = Set(discovery.map(\.id)); #expect(ids.isDisjoint(with: priorDiscoveries)); priorDiscoveries = ids
            let report = await runtime.nativeTimingReport()
            #expect(report.batch.connectionCount == 14)
            let rendered = String(reflecting: report)
            #expect(!rendered.contains("SYNTHETIC-01") && !rendered.contains("SYNTHETIC-02") && !rendered.contains(root.path))
            await runtime.disconnect()
        }
        #expect(identities[0] != identities[1])
    }
}

@Suite struct ProbeTimingPreparationFailureTests {
    @Test func failedInitialConnectionsRemainVisibleAndSurviveSameCardRetry() async throws {
        let clock = ProbeBatchClock(), radio = NativeRuntimeRadio(clock: clock, connectDelay: .seconds(1))
        let runtime = try ProbeRuntime(radio: radio, clock: clock)
        let card = try #require(try await runtime.discover().first)
        await radio.failConnections(3)
        await #expect(throws: ConnectionIssue.connectionFailed) {
            try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
        }
        let first = await runtime.nativeTimingIntervals().filter { $0.phase == .connection && $0.succeeded == false }
        #expect(first.count == 3)
        await radio.failConnections(0)
        var connected = false
        for _ in 0..<10000 {
            do {
                try await runtime.connect(card.id, device: String(repeating: "11", count: 16), transport: String(repeating: "22", count: 16))
                connected = true; break
            } catch ConnectionIssue.busy { await Task.yield() }
        }
        #expect(connected)
        let recovered = await runtime.nativeTimingIntervals()
        #expect(first.allSatisfy { recovered.contains($0) })
        let report = await runtime.nativeTimingReport()
        #expect(report.batch.failedConnectionCount == 3)
        #expect(report.batch.connectionCount == 4)
        #expect(report.batch.rates.requestToSavedBytesPerSecond == nil)
        await runtime.disconnect()
    }
}
