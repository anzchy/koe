import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
@testable import KoeProbeCore

private func recoverySaved(_ item: UUID, id: UUID = UUID(), bytes: UInt64 = 120,
                           request: Duration = .seconds(10), first: Duration? = .seconds(12),
                           last: Duration? = .seconds(16), saved: Duration? = .seconds(20), end: Duration = .seconds(20),
                           boundary: ProbeTimingRequestBoundary = .commandSubmission) -> ProbeTransferTiming {
    ProbeTransferTiming(id: id, itemID: item, requestedAt: request, firstEffectiveByteAt: first,
        lastEffectiveByteAt: last, savedAt: saved, endedAt: end, effectiveBytes: bytes, requestBoundary: boundary)
}
private func recoveryFailure(_ item: UUID, duringReceive: Bool = false) -> ProbeTransferTiming {
    ProbeTransferTiming(itemID: item, requestedAt: .zero,
        firstEffectiveByteAt: duringReceive ? .seconds(1) : nil,
        lastEffectiveByteAt: duringReceive ? .seconds(3) : nil,
        savedAt: nil, endedAt: .seconds(5), effectiveBytes: duringReceive ? 40 : 0,
        requestBoundary: .commandSubmission)
}
private func recoverySnapshot(_ states: [DownloadItemState], sizes: [UInt64] = []) throws -> (ProbeBatchSnapshot, [UUID]) {
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-RATES"),
        firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    var ledger = DownloadBatchLedger(), ids: [UUID] = []
    for (index,state) in states.enumerated() {
        let size: UInt64 = sizes.isEmpty ? 120 : sizes[index]
        let request = DownloadRequest(session: session, entry: RecordingEntry(index: String(index+1),
            originalName: "synthetic-rate-\(index+1)", recordedTime: "20260101000000", byteCount: size), candidate: .none)
        let id = try ledger.append(request); ids.append(id)
        if state == .skipped { try ledger.update(id, state: .failed); try ledger.skip(id) }
        else { try ledger.update(id, state: state, received: state == .saved ? size : 0) }
    }
    return (ProbeBatchSnapshot(state: states.contains(.skipped) ? .partial : .completed,
        progress: ledger.snapshot, currentItemID: nil, reports: [], beganAt: .zero, endedAt: .seconds(100)), ids)
}
private func recoveryScope(_ report: ProbeTimingReport, item: UUID) throws -> ProbeTimingScopeReport {
    try #require(report.items.first { $0.scope == .item(item) })
}

@Suite struct ProbeTimingRecoveryRatesTests {
    @Test func connectionFailureThenSavedRetryDoesNotEraseMeasuredSuccess() throws {
        let (snapshot, ids) = try recoverySnapshot([.saved]), item = ids[0]
        let failed = recoveryFailure(item), saved = recoverySaved(item)
        let attempt = UUID(), retry = UUID()
        let stages = [ProbeTimingInterval(scope: .attempt(attempt), phase: .connection, began: .zero, ended: .seconds(5), succeeded: false),
                      .init(scope: .attempt(retry), phase: .connection, began: .seconds(6), ended: .seconds(8), succeeded: true)]
        let report = ProbeTimingReport(intervals: stages, transfers: [failed,saved], snapshot: snapshot, attemptItems: [attempt:item,retry:item])
        let own = try recoveryScope(report, item: item)
        #expect(own.rates.receivingBytesPerSecond == 30)
        #expect(own.rates.requestToSavedBytesPerSecond == 12)
        #expect(report.batch.rates.receivingBytesPerSecond == 30)
        #expect(report.batch.rates.requestToSavedBytesPerSecond == 12)
        #expect(report.transfers.count == 2 && report.transfers.contains { $0.id == failed.id && $0.savedConfirmationAt == nil })
        #expect(report.stages.count == 2 && report.batch.failedConnectionCount == 1)
        #expect(report.attemptItems == [attempt:item,retry:item])
    }
    @Test func failedReceiveBytesStayRawAndNeverInflateSavedTransferNumerators() throws {
        let (snapshot, ids) = try recoverySnapshot([.saved]), item = ids[0]
        let failed = recoveryFailure(item, duringReceive: true), saved = recoverySaved(item)
        let report = ProbeTimingReport(intervals: [], transfers: [failed,saved], snapshot: snapshot)
        let own = try recoveryScope(report, item: item)
        #expect(failed.receivingBytesPerSecond == 20)
        #expect(report.transfers.first?.rates.receivingBytesPerSecond == 20)
        #expect(report.transfers.first?.effectiveBytes == 40 && report.transfers.first?.savedConfirmationAt == nil)
        #expect(own.rates.receivingBytesPerSecond == 30 && own.rates.requestToSavedBytesPerSecond == 12)
        #expect(report.batch.rates.receivingBytesPerSecond == 30 && report.batch.rates.requestToSavedBytesPerSecond == 12)
    }
    @Test func skippedFailureDoesNotPoisonTheNextSavedItemOrTheBatch() throws {
        let (snapshot, ids) = try recoverySnapshot([.skipped,.saved], sizes: [120,80])
        let failed = recoveryFailure(ids[0], duringReceive: true), saved = recoverySaved(ids[1], bytes: 80)
        let report = ProbeTimingReport(intervals: [], transfers: [failed,saved], snapshot: snapshot)
        let skipped = try recoveryScope(report, item: ids[0]), successful = try recoveryScope(report, item: ids[1])
        #expect(skipped.rates.receivingBytesPerSecond == nil && skipped.rates.requestToSavedBytesPerSecond == nil)
        #expect(successful.rates.receivingBytesPerSecond == 20 && successful.rates.requestToSavedBytesPerSecond == 8)
        #expect(report.batch.rates.receivingBytesPerSecond == 20 && report.batch.rates.requestToSavedBytesPerSecond == 8)
        #expect(report.transfers.count == 2 && report.batchState == .partial)
    }
}

extension ProbeTimingRecoveryRatesTests {
    @Test func mixedItemsUseSavedByteSumsOverTheirOwnMeasuredDurationSums() throws {
        let (snapshot, ids) = try recoverySnapshot([.saved,.saved,.skipped], sizes: [120,80,120])
        let a = recoverySaved(ids[0])
        let b = recoverySaved(ids[1], bytes: 80, request: .seconds(30), first: .seconds(34), last: .seconds(42), saved: .seconds(50), end: .seconds(50))
        let failedA = recoveryFailure(ids[0]), failedSkipped = recoveryFailure(ids[2], duringReceive: true)
        let input = [failedSkipped,b,failedA,a]
        let report = ProbeTimingReport(intervals: [], transfers: input, snapshot: snapshot)
        let ownA = try recoveryScope(report, item: ids[0]), ownB = try recoveryScope(report, item: ids[1]), skipped = try recoveryScope(report, item: ids[2])
        #expect(ownA.rates.receivingBytesPerSecond == 30 && ownA.rates.requestToSavedBytesPerSecond == 12)
        #expect(ownB.rates.receivingBytesPerSecond == 10 && ownB.rates.requestToSavedBytesPerSecond == 4)
        #expect(skipped.rates.receivingBytesPerSecond == nil && skipped.rates.requestToSavedBytesPerSecond == nil)
        #expect(report.batch.rates.receivingBytesPerSecond == 200.0 / 12.0)
        #expect(report.batch.rates.requestToSavedBytesPerSecond == 200.0 / 30.0)
        #expect(report.transfers.map(\.id) == input.map(\.id))
        #expect(input[0] == failedSkipped && input[2] == failedA)
        #expect(report.batch.rates.endToEndBytesPerSecond == snapshot.endToEndBytesPerSecond) // wall policy belongs to R2-M2
    }

    @Test(arguments: ["first", "last", "boundary", "negative", "zero-receive", "zero-request"])
    func otherwiseSavedMissingOrInvalidRequiredEvidenceIsNeverFilteredAway(fault: String) throws {
        let (snapshot, ids) = try recoverySnapshot([.saved,.saved])
        let bad: ProbeTransferTiming
        switch fault {
        case "first": bad = recoverySaved(ids[0], first: nil)
        case "last": bad = recoverySaved(ids[0], last: nil)
        case "boundary": bad = recoverySaved(ids[0], boundary: .unverifiedSourceBegin)
        case "negative": bad = recoverySaved(ids[0], request: .seconds(-1))
        case "zero-receive": bad = recoverySaved(ids[0], last: .seconds(12))
        default: bad = recoverySaved(ids[0], request: .seconds(20), first: .seconds(20), last: .seconds(20))
        }
        let healthy = recoverySaved(ids[1]), failed = recoveryFailure(ids[0], duringReceive: true)
        let report = ProbeTimingReport(intervals: [], transfers: [failed,bad,healthy], snapshot: snapshot)
        let own = try recoveryScope(report, item: ids[0]), healthyItem = try recoveryScope(report, item: ids[1])
        let receiveKnown = fault == "boundary"
        let requestKnown = ["first","last","zero-receive"].contains(fault)
        #expect(own.rates.receivingBytesPerSecond == (receiveKnown ? 30 : nil))
        #expect(own.rates.requestToSavedBytesPerSecond == (requestKnown ? 12 : nil))
        #expect(report.batch.rates.receivingBytesPerSecond == (receiveKnown ? 30 : nil))
        #expect(report.batch.rates.requestToSavedBytesPerSecond == (requestKnown ? 12 : nil))
        #expect(healthyItem.rates.receivingBytesPerSecond == 30 && healthyItem.rates.requestToSavedBytesPerSecond == 12)
        #expect(report.transfers.count == 3 && report.transfers.first?.id == failed.id)
    }

    @Test(arguments: [false,true])
    func savedClaimInConflictingIdCannotDisappearWhenSanitizationClearsItsTimestamp(failedFirst: Bool) throws {
        let item = UUID(), id = UUID()
        let saved = recoverySaved(item, id: id), healthy = recoverySaved(item)
        let failed = ProbeTransferTiming(id: id, itemID: item, requestedAt: .zero,
            firstEffectiveByteAt: nil, lastEffectiveByteAt: nil, savedAt: nil, endedAt: .seconds(5), effectiveBytes: 0)
        let input = failedFirst ? [failed,saved,healthy] : [saved,failed,healthy]
        let report = ProbeTimingReport(intervals: [], transfers: input)
        let own = try recoveryScope(report, item: item)
        #expect(report.issues.contains(.conflictingTransfer))
        #expect(report.transfers.count == 2)
        #expect(own.rates.receivingBytesPerSecond == nil && own.rates.requestToSavedBytesPerSecond == nil)
        #expect(report.batch.rates.receivingBytesPerSecond == nil && report.batch.rates.requestToSavedBytesPerSecond == nil)
    }

    @Test func conflictingSavedOwnerDoesNotLetAnotherItemPublishAHealthySubset() throws {
        let (snapshot, ids) = try recoverySnapshot([.saved,.saved]), id = UUID()
        let failedOwner = ProbeTransferTiming(id: id, itemID: ids[0], requestedAt: .zero, firstEffectiveByteAt: nil,
            lastEffectiveByteAt: nil, savedAt: nil, endedAt: .seconds(5), effectiveBytes: 0)
        let savedOwner = recoverySaved(ids[1], id: id)
        let report = ProbeTimingReport(intervals: [], transfers: [failedOwner,savedOwner,recoverySaved(ids[0]),recoverySaved(ids[1])], snapshot: snapshot)
        let a = try recoveryScope(report, item: ids[0]), b = try recoveryScope(report, item: ids[1])
        #expect(a.rates.receivingBytesPerSecond == nil && b.rates.receivingBytesPerSecond == nil)
        #expect(a.rates.requestToSavedBytesPerSecond == nil && b.rates.requestToSavedBytesPerSecond == nil)
        #expect(report.batch.rates.receivingBytesPerSecond == nil && report.batch.rates.requestToSavedBytesPerSecond == nil)
    }

    @Test func snapshotSavedItemWithoutAnySavedAttemptEvidenceFailsClosed() throws {
        let (snapshot, ids) = try recoverySnapshot([.saved,.saved])
        let unknown = recoverySaved(ids[0], saved: nil)
        let report = ProbeTimingReport(intervals: [], transfers: [unknown,recoverySaved(ids[1])], snapshot: snapshot)
        let own = try recoveryScope(report, item: ids[0]), healthy = try recoveryScope(report, item: ids[1])
        #expect(own.rates.receivingBytesPerSecond == nil && own.rates.requestToSavedBytesPerSecond == nil)
        #expect(healthy.rates.receivingBytesPerSecond == 30 && healthy.rates.requestToSavedBytesPerSecond == 12)
        #expect(report.batch.rates.receivingBytesPerSecond == nil && report.batch.rates.requestToSavedBytesPerSecond == nil)
    }

    @Test func noSavedAttemptsDoNotInventRatesEvenWhenFailedReceivingWasMeasured() throws {
        let item = UUID(), failed = recoveryFailure(item, duringReceive: true)
        for input in [[],[failed],[recoveryFailure(item),failed]] {
            let report = ProbeTimingReport(intervals: [], transfers: input)
            #expect(report.batch.rates.receivingBytesPerSecond == nil && report.batch.rates.requestToSavedBytesPerSecond == nil)
            #expect(report.items.allSatisfy { $0.rates.receivingBytesPerSecond == nil && $0.rates.requestToSavedBytesPerSecond == nil })
            #expect(report.transfers.count == input.count)
        }
        let raw = ProbeTimingReport(intervals: [], transfers: [failed])
        #expect(raw.transfers.first?.rates.receivingBytesPerSecond == 20)
    }

    @Test func eligibleZeroBytesAndOverflowRemainUnmeasured() throws {
        let item = UUID()
        let zero = ProbeTimingReport(intervals: [], transfers: [recoverySaved(item, bytes: 0),recoverySaved(item)])
        #expect(zero.batch.rates.receivingBytesPerSecond == nil && zero.batch.rates.requestToSavedBytesPerSecond == nil)
        let huge = [recoverySaved(item, bytes: .max),recoverySaved(item, bytes: .max)]
        let overflow = ProbeTimingReport(intervals: [], transfers: huge)
        let own = try recoveryScope(overflow, item: item)
        #expect(own.rates.receivingBytesPerSecond == nil && own.rates.requestToSavedBytesPerSecond == nil)
        #expect(overflow.batch.rates.receivingBytesPerSecond == nil && overflow.batch.rates.requestToSavedBytesPerSecond == nil)
    }

    @Test func invalidFailedEvidenceStaysVisibleButDoesNotBecomeSuccessfulWork() throws {
        let item = UUID()
        let failed = recoverySaved(item, bytes: 40, first: .seconds(-1), last: .seconds(3), saved: nil, end: .seconds(5))
        let report = ProbeTimingReport(intervals: [], transfers: [failed,recoverySaved(item)])
        #expect(report.issues.contains(.invalidInterval))
        #expect(report.transfers.count == 2 && report.transfers.first?.id == failed.id)
        #expect(report.batch.rates.receivingBytesPerSecond == 30 && report.batch.rates.requestToSavedBytesPerSecond == 12)
    }
}
