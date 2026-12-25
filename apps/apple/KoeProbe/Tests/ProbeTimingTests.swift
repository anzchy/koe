import Foundation
import Testing
import KoeDownload
import KoeProtocol
import KoeTestSupport
@testable import KoeProbeCore

@Suite struct ProbeTimingTests {
    @Test func speedUsesExplicitMonotonicBoundariesAndDoesNotInventZeroDurationRate() {
        #expect(ProbeTimingMath.rate(bytes: 100, began: .seconds(1), ended: .seconds(5)) == 25)
        #expect(ProbeTimingMath.rate(bytes: 100, began: .seconds(5), ended: .seconds(5)) == nil)
        #expect(ProbeTimingMath.rate(bytes: 100, began: .seconds(5), ended: .seconds(1)) == nil)
    }
    @Test func sharedRawStageIsRecordedOnceAndInvalidTimesReject() async throws {
        let recorder = ProbeTimingRecorder(clock: ProbeBatchClock())
        let interval = ProbeTimingInterval(scope: .batch, phase: .authorizationWait, began: .seconds(2), ended: .seconds(9))
        try await recorder.record(interval); try await recorder.record(interval)
        #expect(await recorder.records().count == 1)
        await #expect(throws: ProbeBatchIssue.invalidTiming) {
            try await recorder.record(ProbeTimingInterval(scope: .batch, phase: .discovery, began: .seconds(9), ended: .seconds(2)))
        }
    }
}

@Suite struct ProbeTimingBoundaryTests {
    @Test func effectiveReceiveSavedConfirmationAndBatchWallRatesHaveDifferentBoundaries() throws {
        let id = UUID()
        let transfer = ProbeTransferTiming(itemID: id, requestedAt: .zero, firstEffectiveByteAt: .seconds(2),
            lastEffectiveByteAt: .seconds(4), savedAt: .seconds(5), endedAt: .seconds(7), effectiveBytes: 100, requestBoundary: .commandSubmission)
        #expect(transfer.receivingBytesPerSecond == 50)
        #expect(transfer.requestToSavedBytesPerSecond == 20)
        var ledger = DownloadBatchLedger()
        let session = probeBatchSession(), entry = probeBatchEntry(1)
        let item = try ledger.append(.init(session: session, entry: entry, candidate: .none))
        try ledger.update(item, state: .saved, received: 73)
        let wall = ProbeBatchSnapshot(state: .completed, progress: ledger.snapshot, currentItemID: nil, reports: [], beganAt: .zero, endedAt: .seconds(10))
        #expect(wall.endToEndBytesPerSecond == 7.3)
    }
    @Test func rawNativePhasesRemainOptionalAndCountFailuresOnlyWhenActuallyKnown() async throws {
        let recorder = ProbeTimingRecorder(clock: ProbeBatchClock())
        #expect(await recorder.connectionCounts() == nil)
        try await recorder.record(.init(scope: .batch, phase: .connection, began: .zero, ended: .seconds(2), succeeded: true))
        try await recorder.record(.init(scope: .batch, phase: .connection, began: .seconds(3), ended: .seconds(5), succeeded: false))
        let count = try #require(await recorder.connectionCounts())
        #expect(count.attempts == 2 && count.failed == 1)
        try await recorder.record(.init(scope: .batch, phase: .connection, began: .seconds(6), ended: .seconds(7)))
        #expect(await recorder.connectionCounts()?.failed == nil)
        let phases = await recorder.records().map(\.phase)
        #expect(!phases.contains(.discovery) && !phases.contains(.authorizationWait))
    }
}

@Suite struct ProbeTimingPipelineTests {
    @Test func validatedUniqueBytesKeepReceiveAndWallRatesButNotAnUnverifiedCommandRate() async throws {
        let baseline = probeBatchList([probeBatchEntry(1)]), source = ProbeBatchSource(), clock = ProbeBatchClock()
        await source.driveManually()
        let auditor = ProbeBatchAuditor(reads: [.value(baseline),.value(baseline)], reconnections: [.value(baseline)])
        await auditor.holdReconnect()
        let root = probeBatchRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let batch = ProbeBatchCoordinator(source: source, auditor: auditor, directory: try DownloadDirectory(root: root), clock: clock)
        try await batch.start(requests: probeBatchRequests(baseline), baseline: baseline)
        try await probeBatchEventually { await source.readyForInput() }
        let payload = try SyntheticHex.decode(probeBatchContract().expected_hex)
        func word(_ value: Int) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: UInt32(value) >> ($0 * 8)) }) }
        let first = try Frame(command: 0x0345, body: word(30) + payload.prefix(30)).encoded()
        let second = try Frame(command: 0x0345, body: word(payload.count) + payload.dropFirst(30)).encoded()
        await clock.advance(.seconds(2))
        await source.send(try Frame(command: 0x0245, body: word(payload.count)).encoded() + first)
        try await probeBatchEventually { await batch.snapshot().progress.receivedBytes == 30 }
        await source.send(first) // identical overlap is not new effective data
        await clock.advance(.seconds(2)); await source.send(second)
        try await probeBatchEventually { await batch.snapshot().progress.receivedBytes == 73 }
        await clock.advance(.seconds(1))
        await source.send(try Frame(command: 0x0445, body: word(payload.count)).encoded()); await source.finishInput()
        try await probeBatchEventually { await auditor.reconnectRegistered() }
        await clock.advance(.seconds(2)); await auditor.releaseReconnect(); await batch.waitUntilSettled()
        let transfer = try #require(await batch.timings.transferRecords().first)
        #expect(transfer.effectiveBytes == 73)
        #expect(transfer.receivingBytesPerSecond == 36.5)
        #expect(transfer.requestBoundary == .unverifiedSourceBegin)
        #expect(transfer.requestToSavedBytesPerSecond == nil) // legacy capture is not a command timestamp
        #expect(await batch.snapshot().endToEndBytesPerSecond == 73.0 / 7.0)
        #expect(await batch.snapshot().state == .completed)
    }
}
