import Foundation
import Testing
import KoeDownload
import KoeProtocol
import KoeSession
@testable import KoeProbeCore

@Suite struct ProbeTimingReportContractTests {
    @Test func unverifiedLegacyBeginCannotClaimCommandToSavedRate() {
        let legacy = ProbeTransferTiming(itemID: UUID(), requestedAt: .zero, firstEffectiveByteAt: .seconds(11),
            lastEffectiveByteAt: .seconds(12), savedAt: .seconds(13), endedAt: .seconds(13), effectiveBytes: 73)
        #expect(legacy.requestBoundary == .unverifiedSourceBegin)
        #expect(legacy.requestToSavedBytesPerSecond == nil)
        #expect(legacy.receivingBytesPerSecond == 73)
    }
}

private struct OldTimingRunner: ProbeNativeDownloadRunning {
    func runNativeBatch(_ authorization: ProbeNativeDownloadAuthorization, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.auditUnavailable }
    func controlNativeBatch(_ action: ProbeNativeDownloadAction, update: @escaping @Sendable (ProbeBatchEvent) async -> Void) async throws -> ProbeBatchSnapshot { throw ProbeBatchIssue.auditUnavailable }
    func cancelNativeBatch() async {}
}

@Suite struct ProbeTimingReportProjectionTests {
    @Test func emptyMeansUnmeasuredWhileExplicitNonOccurrenceHasNoZeroDuration() async throws {
        let old: any ProbeNativeDownloadRunning = OldTimingRunner()
        #expect(await old.nativeTimingIntervals().isEmpty)
        #expect(await old.nativeTransferTimings().isEmpty)
        #expect(await old.nativeTimingReport() == .notMeasured)
        let empty = ProbeTimingReport.notMeasured
        #expect(empty.batch.observation(for: .discovery) == .notMeasured)
        #expect(empty.batch.observation(for: .authorizationWait) == .notMeasured)
        #expect(empty.batch.connectionCount == nil && empty.batch.failedConnectionCount == nil)
        #expect(empty.batch.rates.receivingBytesPerSecond == nil && empty.batch.rates.requestToSavedBytesPerSecond == nil && empty.batch.rates.endToEndBytesPerSecond == nil)
        let marker = ProbeTimingInterval(scope: .batch, phase: .authorizationWait, began: .seconds(3), ended: .seconds(3), observation: .notOccurred)
        #expect(marker.duration == nil)
        let known = ProbeTimingReport(intervals: [marker], transfers: [])
        #expect(known.batch.observation(for: .authorizationWait) == .notOccurred)
        #expect(known.stages.first?.interval == nil)
    }
    @Test func sharedStagesAndTransfersAreCountedOnceAndScopesAreExplicit() throws {
        let item = UUID(), attempt = UUID()
        let shared = ProbeTimingInterval(scope: .batch, phase: .authorizationWait, began: .seconds(1), ended: .seconds(4))
        let connection = ProbeTimingInterval(scope: .attempt(attempt), phase: .connection, began: .seconds(4), ended: .seconds(6), succeeded: false)
        let transfer = ProbeTransferTiming(itemID: item, requestedAt: .seconds(6), firstEffectiveByteAt: .seconds(7),
            lastEffectiveByteAt: .seconds(8), savedAt: .seconds(9), endedAt: .seconds(9), effectiveBytes: 60, requestBoundary: .commandSubmission)
        let report = ProbeTimingReport(intervals: [shared,shared,connection,connection], transfers: [transfer,transfer], attemptItems: [attempt:item])
        #expect(report.stages.count == 2 && report.transfers.count == 1)
        #expect(report.batch.connectionCount == 1 && report.batch.failedConnectionCount == 1)
        let own = try #require(report.items.first)
        #expect(own.scope == .item(item))
        #expect(own.connectionCount == 1)
        #expect(own.observation(for: .authorizationWait) == .notMeasured) // shared work is not copied into each item
        #expect(own.rates.receivingBytesPerSecond == 60)
        #expect(own.rates.requestToSavedBytesPerSecond == 20)
        #expect(own.rates.endToEndBytesPerSecond == nil)
    }
    @Test func knownCommandBoundsAreRepresentedButLegacyBeginIsNeverRelabelled() throws {
        let id = UUID()
        let known = ProbeTransferTiming(itemID: id, requestedAt: .seconds(10), firstEffectiveByteAt: .seconds(11),
            lastEffectiveByteAt: .seconds(12), savedAt: .seconds(13), endedAt: .seconds(13), effectiveBytes: 73, requestBoundary: .commandSubmission)
        let report = ProbeTimingReport(intervals: [], transfers: [known])
        let exported: [ProbeTimingTransferReport] = report.transfers
        let value: ProbeTimingTransferReport = try #require(exported.first)
        #expect(value.commandRequestedAt == .seconds(10) && value.firstByteWait == .seconds(1))
        #expect(value.rates.receivingBytesPerSecond == 73 && value.rates.requestToSavedBytesPerSecond == 73.0 / 3.0)
        let legacy = ProbeTransferTiming(itemID: id, requestedAt: .zero, firstEffectiveByteAt: .seconds(11),
            lastEffectiveByteAt: .seconds(12), savedAt: .seconds(13), endedAt: .seconds(13), effectiveBytes: 73)
        let rawStage = ProbeTimingInterval(scope: .item(id), phase: .firstByteWait, began: .zero, ended: .seconds(11))
        let pending = ProbeTimingReport(intervals: [rawStage], transfers: [legacy])
        #expect(rawStage.duration == nil)
        #expect(pending.transfers.first?.commandRequestedAt == nil && pending.transfers.first?.firstByteWait == nil)
        #expect(pending.batch.rates.requestToSavedBytesPerSecond == nil)
        #expect(pending.stages.first?.observation == .notMeasured && pending.stages.first?.interval == nil)
    }
    @Test func conflictingOrInvalidEvidenceCannotBecomeMeasuredCounters() {
        let first = ProbeTimingInterval(scope: .batch, phase: .connection, began: .zero, ended: .seconds(1), succeeded: true)
        let conflict = ProbeTimingInterval(id: first.id, scope: .batch, phase: .connection, began: .zero, ended: .seconds(2), succeeded: false)
        let report = ProbeTimingReport(intervals: [first,conflict], transfers: [])
        #expect(report.issues.contains(.conflictingStage))
        #expect(report.batch.connectionCount == nil && report.batch.failedConnectionCount == nil)
        #expect(report.stages.first?.observation == .notMeasured)
        let invalid = ProbeTimingReport(intervals: [.init(scope: .batch, phase: .discovery, began: .seconds(5), ended: .seconds(1))], transfers: [])
        #expect(invalid.issues.contains(.invalidInterval))
        #expect(invalid.stages.first?.interval == nil)
    }
    @Test func inclusiveAndHumanPauseMeaningsArePublishedWithoutInventingCapture() {
        let report = ProbeTimingReport.notMeasured
        #expect(report.endToEndIncludesManualPauses && report.stageDurationsAreNotAdditive)
        #expect(report.batch.observation(for: .manualPause) == .notMeasured)
        #expect(ProbeTimingPhase.retentionReview.includesNestedStages)
        #expect(ProbeTimingPhase.reconnect.includesNestedStages)
        #expect(ProbeTimingPhase.requestToSaved.includesNestedStages)
        #expect(!ProbeTimingPhase.receiving.includesNestedStages)
    }
}

@Suite struct ProbeTimingReportPrivacyTests {
    @Test func snapshotProjectionContainsNoSourceIdentityFilenameLocationOrCredential() throws {
        let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-PRIVATE-SERIAL"),
            firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        let entry = RecordingEntry(index: "1", originalName: "SYNTHETIC-PRIVATE-NAME", recordedTime: "20260101000000", byteCount: 73)
        var ledger = DownloadBatchLedger()
        let item = try ledger.append(DownloadRequest(session: session, entry: entry, candidate: .none))
        try ledger.update(item, state: .saved, received: 73)
        let copy = LocalCopy(location: URL(fileURLWithPath: "/synthetic-private-location/never-opened.ogg"), byteCount: 73, contentDigest: "SYNTHETIC-PRIVATE-DIGEST")
        let privateReport = ProbeBatchItemReport(id: item, ordinal: 1,
            report: DownloadReport(download: .saved(copy), retention: RetentionResult(status: .present)), observations: [], issue: nil)
        let snapshot = ProbeBatchSnapshot(state: .completed, progress: ledger.snapshot, currentItemID: nil,
            reports: [privateReport], beganAt: .zero, endedAt: .seconds(10))
        let safe = snapshot.timingReport(intervals: [], transfers: [])
        #expect(safe.batch.rates.endToEndBytesPerSecond == 7.3)
        #expect(safe.items.first?.ordinal == 1)
        let rendered = String(reflecting: safe)
        for forbidden in ["SYNTHETIC-PRIVATE-SERIAL", "SYNTHETIC-PRIVATE-NAME", "synthetic-private-location", "SYNTHETIC-PRIVATE-DIGEST", "20260101000000"] {
            #expect(!rendered.contains(forbidden))
        }
    }
    @Test func runtimeProtocolQueryIsInertWhenNothingWasMeasured() async throws {
        let runtime = try ProbeRuntime(radio: NativeRuntimeRadio())
        let runner: any ProbeNativeDownloadRunning = runtime
        #expect(await runner.nativeTimingReport() == .notMeasured)
        #expect(await runner.nativeTimingIntervals().isEmpty)
        #expect(await runner.nativeTransferTimings().isEmpty)
    }
}

@Suite struct ProbeTimingReportInvalidDataTests {
    @Test func inconsistentTransferClockBoundsRemainUnmeasured() {
        let invalid = ProbeTransferTiming(itemID: UUID(), requestedAt: .seconds(10), firstEffectiveByteAt: .seconds(8),
            lastEffectiveByteAt: .seconds(12), savedAt: .seconds(11), endedAt: .seconds(10), effectiveBytes: 73, requestBoundary: .commandSubmission)
        let report = ProbeTimingReport(intervals: [], transfers: [invalid])
        #expect(report.issues.contains(.invalidInterval))
        #expect(report.transfers.first?.effectiveBytes == nil)
        #expect(report.transfers.first?.commandRequestedAt == nil)
        #expect(report.batch.rates.receivingBytesPerSecond == nil && report.batch.rates.requestToSavedBytesPerSecond == nil)
    }
}

@Suite struct ProbeTimingAttemptMappingTests {
    @Test func missingMappingStaysUnknownAndNeverUsesArrayOrder() throws {
        let item = UUID(), attempt = UUID()
        let transfer = ProbeTransferTiming(itemID: item, requestedAt: .zero, firstEffectiveByteAt: .seconds(1), lastEffectiveByteAt: .seconds(2), savedAt: .seconds(3), endedAt: .seconds(3), effectiveBytes: 73)
        let stage = ProbeTimingInterval(scope: .attempt(attempt), phase: .connection, began: .zero, ended: .seconds(1), succeeded: true)
        let report = ProbeTimingReport(intervals: [stage], transfers: [transfer])
        #expect(report.attemptItems.isEmpty)
        #expect(report.attemptItems[attempt] == nil)
        #expect(report.items.first?.connectionCount == nil)
        #expect(report.stages.first?.scope == .attempt(attempt))
    }
    @Test func unorderedRetryAttemptsPreserveTheExactExplicitItemMapping() throws {
        let session = probeBatchSession()
        var ledger = DownloadBatchLedger()
        let first = try ledger.append(.init(session: session, entry: probeBatchEntry(1), candidate: .none))
        let second = try ledger.append(.init(session: session, entry: probeBatchEntry(2), candidate: .none))
        let a = UUID(), retryA = UUID(), b = UUID(), unused = UUID()
        let mapping = [a:first,retryA:first,b:second,unused:second]
        let intervals = [ProbeTimingInterval(scope: .attempt(b), phase: .connection, began: .seconds(4), ended: .seconds(5), succeeded: true),
                         .init(scope: .attempt(retryA), phase: .connection, began: .seconds(2), ended: .seconds(3), succeeded: true),
                         .init(scope: .attempt(a), phase: .connection, began: .zero, ended: .seconds(1), succeeded: false)]
        let snapshot = ProbeBatchSnapshot(state: .paused(.downloadFailed), progress: ledger.snapshot, currentItemID: first, reports: [], beganAt: .zero, endedAt: .seconds(5))
        let report = ProbeTimingReport(intervals: intervals, transfers: [], snapshot: snapshot, attemptItems: mapping)
        #expect(report.attemptItems == mapping)
        let one = try #require(report.items.first { $0.scope == .item(first) })
        let two = try #require(report.items.first { $0.scope == .item(second) })
        #expect(one.ordinal == 1 && one.connectionCount == 2 && one.failedConnectionCount == 1)
        #expect(two.ordinal == 2 && two.connectionCount == 1 && two.failedConnectionCount == 0)
        #expect(report.batch.connectionCount == 3)
        #expect(report.stages.map(\.scope) == [.attempt(b),.attempt(retryA),.attempt(a)])
    }
}
