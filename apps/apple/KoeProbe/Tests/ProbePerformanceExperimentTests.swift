import Foundation
import Testing
import KoeDownload
import KoeSession
@testable import KoeProbeCore

@Suite struct ProbePerformanceExperimentTests {
    private func range(_ a: Int, _ b: Int) throws -> ProbeMonotonicTimingRange {
        try .init(began: .seconds(a), ended: .seconds(b))
    }
    private func report(_ a: Int, _ b: Int) -> ProbeTimingReport {
        .init(intervals: [.init(scope: .batch, phase: .batchEndToEnd, began: .seconds(a), ended: .seconds(b))], transfers: [])
    }
    private func proven() -> ProbePerformanceEvidence {
        var e = ProbePerformanceEvidence()
        e.separatelyAuthorized = true; e.sameVerifiedCard = true; e.completeIndependentCounts = true
        e.oldStreamEndedAndIsolated = true; e.uniqueDataAndCompletionOwnership = true
        e.independentChannels = true; e.comparablePerItemRetention = true
        return e
    }
    @Test func defaultsPlanThreeAAndKeepBothUntestedReasons() {
        let plan = ProbePerformanceExperiment.plan(evidence: [:])
        #expect(plan.order == [.a, .a, .a])
        #expect(plan.untested[.b]?.contains(.streamIsolationMissing) == true)
        #expect(plan.untested[.c]?.contains(.independentChannelsMissing) == true)
    }
    @Test func allProvenSchemesAlternateAndCannotRequestFewerThanThreeCycles() {
        let plan = ProbePerformanceExperiment.plan(evidence: [.b: proven(), .c: proven()], cycles: 1)
        #expect(plan.order == [.a, .b, .c, .a, .b, .c, .a, .b, .c])
        #expect(plan.untested.isEmpty)
        let pair = ProbePerformanceExperiment.plan(evidence: [.c: proven()])
        #expect(pair.order == [.a, .c, .a, .c, .a, .c])
    }
    @Test func serialBStillRequiresIsolationAndCNeedsActualChannelEvidence() {
        var e = proven(); e.oldStreamEndedAndIsolated = false
        #expect(ProbePerformanceExperiment.preflight(.b, evidence: e) == [.streamIsolationMissing])
        e = proven(); e.independentChannels = false
        #expect(ProbePerformanceExperiment.preflight(.c, evidence: e) == [.independentChannelsMissing])
        #expect(ProbePerformanceExperiment.preflight(.b, evidence: e).isEmpty)
    }
    @Test func exclusionsAreClippedUnionAndConnectionRecoveryStayInWall() throws {
        let value = ProbePerformanceExperiment.measurement(report: report(10, 30), exclusions: [
            .init(.firstSystemAuthorization, try range(0, 14)),
            .init(.humanWait, try range(12, 16)), .init(.humanWait, try range(28, 40)),
            .init(.normalConnection, try range(16, 20)), .init(.failureRecovery, try range(20, 28))])
        #expect(value.rawWall == .seconds(20))
        #expect(value.excluded == .seconds(8))
        #expect(value.adjusted == .seconds(12))
    }
    @Test func missingOrConflictingWallStaysUnknownAndSharedStageIsNotAdded() {
        #expect(ProbePerformanceExperiment.measurement(report: .notMeasured, exclusions: []).adjusted == nil)
        let id = UUID()
        let shared = ProbeTimingInterval(id: id, scope: .batch, phase: .batchEndToEnd, began: .zero, ended: .seconds(10))
        let r = ProbeTimingReport(intervals: [shared, shared,
            .init(scope: .batch, phase: .reconnect, began: .seconds(2), ended: .seconds(7))], transfers: [])
        #expect(ProbePerformanceExperiment.measurement(report: r, exclusions: []).rawWall == .seconds(10))
        let bad = ProbeTimingReport(intervals: [shared,
            .init(id: id, scope: .batch, phase: .batchEndToEnd, began: .zero, ended: .seconds(11))], transfers: [])
        #expect(ProbePerformanceExperiment.measurement(report: bad, exclusions: []).rawWall == nil)
        let attempt = UUID(), item = UUID()
        let conflict = ProbeTimingReport(intervals: [shared], transfers: [
            .init(id: attempt, itemID: item, requestedAt: .zero, firstEffectiveByteAt: .seconds(1),
                  lastEffectiveByteAt: .seconds(2), savedAt: .seconds(3), endedAt: .seconds(3), effectiveBytes: 73),
            .init(id: attempt, itemID: item, requestedAt: .zero, firstEffectiveByteAt: .seconds(1),
                  lastEffectiveByteAt: .seconds(2), savedAt: .seconds(3), endedAt: .seconds(3), effectiveBytes: 74)])
        // A bad transfer forbids adoption but does not erase an independent known wall.
        #expect(ProbePerformanceExperiment.measurement(report: conflict, exclusions: []).rawWall == .seconds(10))
    }
}

// Every fixture below is synthetic, including branches that simulate a future
// device-observation producer. Nothing opens the synthetic URL or touches a card.
@Suite struct ProbePerformanceLedgerTests {
    private func context() -> ProbePerformanceContext {
        .init(experiment: UUID(), card: UUID(), mac: UUID(), sampleGroup: UUID(), configuration: UUID())
    }
    private func evidence() -> ProbePerformanceEvidence {
        var e = ProbePerformanceEvidence()
        e.separatelyAuthorized = true; e.sameVerifiedCard = true; e.completeIndependentCounts = true
        e.oldStreamEndedAndIsolated = true; e.uniqueDataAndCompletionOwnership = true
        e.independentChannels = true; e.comparablePerItemRetention = true
        return e
    }
    private func round(_ context: ProbePerformanceContext, scheme: ProbePerformanceScheme = .a,
                       seconds: Int = 100, status: ProbePerformanceRoundStatus = .complete,
                       retention: ProbePerformanceRetentionTiming = .equivalentPerItem,
                       retentionStatus: RetentionStatus = .present, audits: Bool = true,
                       bytes: Bool = true, decode: Bool = true, failure: ProbePerformanceFailure? = nil,
                       expectedCount: Int = 1, supplements: UUID? = nil,
                       provenance: ProbePerformanceProvenance = .synthetic,
                       exclusions: [ProbePerformanceExclusion] = [],
                       beforeSnapshot: ListSnapshot? = nil, afterSnapshot: ListSnapshot? = nil,
                       auditIssue: ProbeBatchIssue? = nil, afterAt: Int? = nil) -> ProbePerformanceRound {
        let item = UUID(), snapshot = beforeSnapshot ?? probeBatchList([probeBatchEntry(1)])
        let observations: [ProbeAuditObservation] = audits ? [
            .init(point: .before, at: .seconds(1), snapshot: snapshot),
            .init(point: .after, at: .seconds(afterAt ?? max(1, seconds - 2)), snapshot: afterSnapshot ?? snapshot, issue: auditIssue),
            .init(point: .reconnected, at: .seconds(max(1, seconds - 1)), snapshot: snapshot)] : []
        let copy = LocalCopy(location: URL(fileURLWithPath: "/synthetic/never-opened.ogg"), byteCount: 73, contentDigest: "synthetic-digest")
        let report = ProbeBatchItemReport(id: item, ordinal: 1,
            report: .init(download: .saved(copy), retention: .init(status: retentionStatus)), observations: observations, issue: nil)
        let timing = ProbeTimingReport(intervals: [
            .init(scope: .batch, phase: .batchEndToEnd, began: .zero, ended: .seconds(seconds)),
            .init(scope: .batch, phase: .connection, began: .zero, ended: .seconds(1), succeeded: true)
        ], transfers: [.init(itemID: item, requestedAt: .seconds(2), firstEffectiveByteAt: .seconds(3),
            lastEffectiveByteAt: .seconds(4), savedAt: .seconds(5), endedAt: .seconds(5), effectiveBytes: 73,
            requestBoundary: .commandSubmission)])
        return .init(scheme: scheme, context: context, provenance: provenance, status: status,
            retentionTiming: retention, timing: timing, items: [report], expectedItemCount: expectedCount,
            sameSourceBytesVerified: bytes, completeDecodeVerified: decode, exclusions: exclusions,
            failure: failure, retryCount: 0, supplements: supplements)
    }
    @Test func ledgerKeepsFailedNotRunAndSupplementRoundsWithoutOverwriting() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c)
        let failure = round(c, seconds: 700, status: .failed, failure: .operation(.receiving))
        let notRun = round(c, status: .notRun)
        let retry = round(c, supplements: failure.id)
        try ledger.append(failure); try ledger.append(notRun); try ledger.append(retry)
        #expect(ledger.rounds.map(\.id) == [failure.id, notRun.id, retry.id])
        #expect(ledger.rounds.first?.failure == .operation(.receiving))
        #expect(ledger.rounds.first?.measurement.rawWall == .seconds(700))
        #expect(ledger.rounds.last?.supplements == failure.id)
        #expect(ledger.summary(.a).failedRounds == 1)
        #expect(ledger.summary(.a).untestedRounds == 1)
        #expect(ledger.summary(.a).validRounds == 1)
        #expect(ledger.summary(.a).adjustedMedian == nil)
        #expect(throws: ProbePerformanceLedgerIssue.duplicateRound) { try ledger.append(retry) }
    }
    @Test func frozenContextChecksEveryDimensionAndDoesNotConsumeRejectedSlot() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c)
        let changed: [ProbePerformanceContext] = [
            .init(experiment: UUID(), card: c.card, mac: c.mac, sampleGroup: c.sampleGroup, configuration: c.configuration),
            .init(experiment: c.experiment, card: UUID(), mac: c.mac, sampleGroup: c.sampleGroup, configuration: c.configuration),
            .init(experiment: c.experiment, card: c.card, mac: UUID(), sampleGroup: c.sampleGroup, configuration: c.configuration),
            .init(experiment: c.experiment, card: c.card, mac: c.mac, sampleGroup: UUID(), configuration: c.configuration),
            .init(experiment: c.experiment, card: c.card, mac: c.mac, sampleGroup: c.sampleGroup, configuration: UUID())]
        for value in changed {
            #expect(throws: ProbePerformanceLedgerIssue.contextChanged) { try ledger.append(round(value)) }
        }
        #expect(throws: ProbePerformanceLedgerIssue.provenanceChanged) {
            try ledger.append(round(c, provenance: .deviceObservation))
        }
        #expect(ledger.rounds.isEmpty)
        try ledger.append(round(c))
        #expect(ledger.rounds.count == 1)
    }
    @Test func scheduleEnforcesAlternationAndSupplementMustReferenceExistingFailure() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c, evidence: [.b: evidence()])
        #expect(throws: ProbePerformanceLedgerIssue.wrongSchemeOrder) { try ledger.append(round(c, scheme: .b)) }
        let first = round(c); try ledger.append(first)
        #expect(throws: ProbePerformanceLedgerIssue.wrongSchemeOrder) { try ledger.append(round(c)) }
        #expect(throws: ProbePerformanceLedgerIssue.invalidSupplement) {
            try ledger.append(round(c, scheme: .b, supplements: UUID()))
        }
        try ledger.append(round(c, scheme: .b))
        #expect(throws: ProbePerformanceLedgerIssue.invalidSupplement) { try ledger.append(round(c, supplements: first.id)) }
        #expect(ledger.rounds.count == 2)
    }
    @Test func threeSuccessfulCompleteRoundsRequiredAndEvenMedianUsesMiddlePair() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c)
        try ledger.append(round(c, seconds: 100)); try ledger.append(round(c, seconds: 120))
        #expect(ledger.summary(.a).validRounds == 2)
        #expect(ledger.summary(.a).adjustedMedian == nil)
        try ledger.append(round(c, seconds: 80))
        #expect(ledger.summary(.a).rawMedian == .seconds(100))
        try ledger.append(round(c, seconds: 140))
        #expect(ledger.summary(.a).adjustedMedian == .seconds(110))
    }
    @Test func completeFlagCannotReplaceBytesDecodeCountsAndPerItemAuditEvidence() {
        let c = context()
        #expect(round(c).validForComparison)
        #expect(!round(c, bytes: false).validForComparison)
        #expect(!round(c, decode: false).validForComparison)
        #expect(!round(c, audits: false).validForComparison)
        #expect(!round(c, expectedCount: 2).validForComparison)
        #expect(!round(c, expectedCount: 0).validForComparison)
        #expect(!round(c, retentionStatus: .unknown).validForComparison)
        #expect(!round(c, retentionStatus: .anomalous).validForComparison)
        #expect(!round(c, status: .failed).validForComparison)
        #expect(!round(c, failure: .integrity).validForComparison)
    }
    @Test func strongIdentityCompleteCatalogAndAuditOrderAreIndependentControls() {
        let c = context(), original = probeBatchList([probeBatchEntry(1)])
        #expect(round(c, beforeSnapshot: original).validForComparison)
        #expect(!round(c, beforeSnapshot: original, afterSnapshot: probeBatchList([probeBatchEntry(2)], session: original.session)).validForComparison)
        #expect(!round(c, beforeSnapshot: original, afterSnapshot: probeBatchList([probeBatchEntry(1)], session: probeBatchSession("SYNTHETIC-OTHER"))).validForComparison)
        #expect(!round(c, beforeSnapshot: original, afterSnapshot: probeBatchList([probeBatchEntry(1)], session: original.session, complete: false)).validForComparison)
        #expect(!round(c, beforeSnapshot: original, auditIssue: .auditUnavailable).validForComparison)
        #expect(!round(c, beforeSnapshot: original, afterAt: 2).validForComparison)
        let weak = SessionContext(generation: UUID(), identity: .weakAdvertisement(manufacturerPrefix: Data([1,2,3,4,5,6]), name: "synthetic"),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        #expect(!round(c, beforeSnapshot: probeBatchList([probeBatchEntry(1)], session: weak)).validForComparison)
        let incompleteCount = ListSnapshot(session: original.session, independentCount: nil, entries: original.entries,
            coveredRanges: original.coveredRanges, completeness: .complete)
        #expect(!round(c, beforeSnapshot: incompleteCount).validForComparison)
    }
    @Test func unknownBatchOnlyOrZeroWallCannotEnterAdoptionMedian() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c)
        for value in [round(c, retention: .unknown), round(c, retention: .batchEndOnly), round(c, seconds: 0)] {
            try ledger.append(value)
            #expect(!value.validForComparison)
        }
        #expect(ledger.rounds.count == 3)
        #expect(ledger.summary(.a).adjustedMedian == nil)
        #expect(ledger.compare(.b).recommendation == .retainA)
    }
    @Test func exactEightyPercentOnlySuggestsAndSyntheticDoesNotClaimDeviceAdoption() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c, evidence: [.b: evidence()])
        for (a,b) in [(100,80),(120,79),(80,80)] {
            try ledger.append(round(c, seconds: a)); try ledger.append(round(c, scheme: .b, seconds: b))
        }
        let comparison = ledger.compare(.b)
        #expect(ledger.summary(.a).adjustedMedian == .seconds(100))
        #expect(ledger.summary(.b).adjustedMedian == .seconds(80))
        #expect(comparison.recommendation == .syntheticThresholdMet)
        #expect(abs((comparison.savingFraction ?? 0) - 0.2) < 0.000001)
        #expect(comparison.provenance == .synthetic)
        #expect(ledger.compare(.c).recommendation == .retainA)
        // Simulated future device-producer input still only yields a suggestion.
        var observed = ProbePerformanceLedger(context: c, provenance: .deviceObservation, evidence: [.b: evidence()])
        var noChannelProof = ProbePerformanceLedger(context: c, evidence: [.c: evidence()])
        for _ in 0..<3 {
            try observed.append(round(c, provenance: .deviceObservation))
            try observed.append(round(c, scheme: .b, seconds: 80, provenance: .deviceObservation))
            try noChannelProof.append(round(c))
            try noChannelProof.append(round(c, scheme: .c, seconds: 70))
        }
        #expect(observed.compare(.b).recommendation == .considerForSeparateDecision)
        #expect(noChannelProof.summary(.c).adjustedMedian == .seconds(70))
        #expect(noChannelProof.compare(.c).recommendation == .retainA)
        var mislabeledCard = ProbePerformanceLedger(context: c, evidence: [.b: evidence()])
        for _ in 0..<3 {
            try mislabeledCard.append(round(c))
            try mislabeledCard.append(round(c, scheme: .b, seconds: 70,
                beforeSnapshot: probeBatchList([probeBatchEntry(1)], session: probeBatchSession("SYNTHETIC-OTHER-CARD"))))
        }
        // Opaque context equality cannot override contradictory strong identities.
        #expect(mislabeledCard.summary(.b).validRounds == 3)
        #expect(mislabeledCard.compare(.b).recommendation == .retainA)
    }
    @Test func justAboveEightyPercentKeepsAAndRawAdjustedMediansAreSeparate() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c, evidence: [.b: evidence()])
        let wait = ProbePerformanceExclusion(.humanWait, try .init(began: .zero, ended: .seconds(20)))
        for _ in 0..<3 {
            try ledger.append(round(c, seconds: 120, exclusions: [wait]))
            try ledger.append(round(c, scheme: .b, seconds: 101, exclusions: [wait]))
        }
        #expect(ledger.summary(.a).rawMedian == .seconds(120))
        #expect(ledger.summary(.a).adjustedMedian == .seconds(100))
        #expect(ledger.summary(.b).adjustedMedian == .seconds(81))
        #expect(ledger.compare(.b).recommendation == .retainA)
    }
    @Test func unresolvedIntegrityOrRetentionFailureBlocksAdoptionDespiteThreeLaterSuccesses() throws {
        for failure in [ProbePerformanceFailure.integrity, .retention, .mixedStream, .catalogChange] {
            let c = context(); var ledger = ProbePerformanceLedger(context: c, evidence: [.b: evidence()])
            try ledger.append(round(c))
            let bad = round(c, scheme: .b, status: .failed, failure: failure); try ledger.append(bad)
            for index in 0..<3 {
                try ledger.append(round(c))
                try ledger.append(round(c, scheme: .b, seconds: 70, supplements: index == 0 ? bad.id : nil))
            }
            #expect(ledger.summary(.b).validRounds == 3)
            #expect(ledger.summary(.b).failedRounds == 1)
            #expect(ledger.compare(.b).recommendation == .retainA)
        }
    }
    @Test func ordinaryFailedRoundCanBeSupplementedButNeverSilentlyRemoved() throws {
        let c = context(); var ledger = ProbePerformanceLedger(context: c, evidence: [.b: evidence()])
        try ledger.append(round(c))
        let failed = round(c, scheme: .b, status: .failed, failure: .operation(.connection)); try ledger.append(failed)
        for index in 0..<3 {
            try ledger.append(round(c)); try ledger.append(round(c, scheme: .b, seconds: 70, supplements: index == 0 ? failed.id : nil))
        }
        #expect(ledger.rounds.count == 8)
        #expect(ledger.summary(.b).failedRounds == 1)
        #expect(ledger.compare(.b).recommendation == .syntheticThresholdMet)
    }
}

@Suite struct ProbePerformanceOverlapTests {
    private func round(provenance: ProbePerformanceProvenance = .synthetic,
                       secondStart: Int = 4, differentClock: Bool = false,
                       differentChannel: Bool = true, verified: Bool = true,
                       zeroBytes: Bool = false, channelEvidence: Bool = true,
                       mixedProvenance: Bool = false, sameItem: Bool = false) -> ProbePerformanceRound {
        let first = UUID(), second = UUID(), clock = UUID(), channel = UUID()
        let a = ProbeTransferTiming(itemID: UUID(), requestedAt: .seconds(1), firstEffectiveByteAt: .seconds(2),
            lastEffectiveByteAt: .seconds(6), savedAt: .seconds(8), endedAt: .seconds(8), effectiveBytes: 73)
        let b = ProbeTransferTiming(itemID: sameItem ? a.itemID : UUID(), requestedAt: .seconds(1), firstEffectiveByteAt: .seconds(secondStart),
            lastEffectiveByteAt: .seconds(8), savedAt: .seconds(9), endedAt: .seconds(9), effectiveBytes: zeroBytes ? 0 : 73)
        // UUIDs explicitly identify observations; they are not channel proof.
        let ta = ProbeTransferTiming(id: first, itemID: a.itemID, requestedAt: a.requestedAt,
            firstEffectiveByteAt: a.firstEffectiveByteAt, lastEffectiveByteAt: a.lastEffectiveByteAt,
            savedAt: a.savedAt, endedAt: a.endedAt, effectiveBytes: a.effectiveBytes)
        let tb = ProbeTransferTiming(id: second, itemID: b.itemID, requestedAt: b.requestedAt,
            firstEffectiveByteAt: b.firstEffectiveByteAt, lastEffectiveByteAt: b.lastEffectiveByteAt,
            savedAt: b.savedAt, endedAt: b.endedAt, effectiveBytes: b.effectiveBytes)
        let timing = ProbeTimingReport(intervals: [.init(scope: .batch, phase: .batchEndToEnd, began: .zero, ended: .seconds(10))], transfers: [ta,tb])
        let channels: [ProbePerformanceChannelObservation] = channelEvidence ? [
            .init(attempt: first, channel: channel, clock: clock, ownershipVerified: verified, provenance: provenance),
            .init(attempt: second, channel: differentChannel ? UUID() : channel, clock: differentClock ? UUID() : clock,
                  ownershipVerified: verified, provenance: mixedProvenance ? .deviceObservation : provenance)] : []
        return .init(scheme: .c, context: .init(experiment: UUID(), card: UUID(), mac: UUID(), sampleGroup: UUID(), configuration: UUID()),
            provenance: provenance, status: .complete, timing: timing, items: [], expectedItemCount: 2, channels: channels)
    }
    @Test func syntheticOverlapNeverBecomesHardwareEvidenceAndTouchingIsNotOverlap() {
        #expect(round().overlap == .synthetic(.seconds(2)))
        #expect(round(provenance: .deviceObservation).overlap == .deviceObservation(.seconds(2)))
        #expect(round(secondStart: 6).overlap == .notOverlapping)
        #expect(round(secondStart: 7).overlap == .notOverlapping)
    }
    @Test func attemptsDoNotProveChannelsOwnershipClockOrEffectiveBytes() {
        #expect(round(channelEvidence: false).overlap == .insufficientEvidence)
        #expect(round(differentClock: true).overlap == .insufficientEvidence)
        #expect(round(differentChannel: false).overlap == .insufficientEvidence)
        #expect(round(verified: false).overlap == .insufficientEvidence)
        #expect(round(zeroBytes: true).overlap == .insufficientEvidence)
        #expect(round(mixedProvenance: true).overlap == .insufficientEvidence)
        #expect(round(sameItem: true).overlap == .insufficientEvidence)
    }
}
