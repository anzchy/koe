import Foundation

/// Offline analysis only. No type here sends, reconnects, retries or enables a scheme.
public enum ProbePerformanceScheme: String, CaseIterable, Sendable { case a, b, c }
public enum ProbePerformanceProvenance: Sendable { case synthetic, deviceObservation }
public enum ProbePerformanceRetentionTiming: Sendable { case equivalentPerItem, batchEndOnly, unknown }
public enum ProbePerformanceExclusionKind: Sendable { case firstSystemAuthorization, humanWait, normalConnection, failureRecovery }
public struct ProbePerformanceExclusion: Sendable {
    public let kind: ProbePerformanceExclusionKind
    public let range: ProbeMonotonicTimingRange
    public init(_ kind: ProbePerformanceExclusionKind, _ range: ProbeMonotonicTimingRange) { self.kind = kind; self.range = range }
}
/// Opaque, caller-redacted labels; never pass serials, filenames, credentials or paths.
public struct ProbePerformanceContext: Equatable, Sendable {
    public let experiment: UUID
    public let card: UUID
    public let mac: UUID
    public let sampleGroup: UUID
    public let configuration: UUID
    public init(experiment: UUID, card: UUID, mac: UUID, sampleGroup: UUID, configuration: UUID) {
        self.experiment = experiment; self.card = card; self.mac = mac
        self.sampleGroup = sampleGroup; self.configuration = configuration
    }
}
public struct ProbePerformanceEvidence: Sendable {
    public var separatelyAuthorized = false
    public var sameVerifiedCard = false
    public var completeIndependentCounts = false
    public var oldStreamEndedAndIsolated = false
    public var uniqueDataAndCompletionOwnership = false
    public var independentChannels = false
    public var comparablePerItemRetention = false
    public init() {}
}
public enum ProbePerformanceGateIssue: String, Equatable, Sendable {
    case authorizationMissing, cardUnverified, independentCountsMissing, streamIsolationMissing
    case ownershipMissing, independentChannelsMissing, retentionEvidenceMissing
}
public struct ProbePerformancePlan: Sendable {
    public let order: [ProbePerformanceScheme]
    public let untested: [ProbePerformanceScheme: [ProbePerformanceGateIssue]]
}
public struct ProbePerformanceMeasurement: Sendable {
    public let rawWall: Duration?
    public let excluded: Duration?
    public let adjusted: Duration?
}
public enum ProbePerformanceExperiment {
    public static func preflight(_ scheme: ProbePerformanceScheme, evidence: ProbePerformanceEvidence) -> [ProbePerformanceGateIssue] {
        guard scheme != .a else { return [] }
        var issues: [ProbePerformanceGateIssue] = []
        if !evidence.separatelyAuthorized { issues.append(.authorizationMissing) }
        if !evidence.sameVerifiedCard { issues.append(.cardUnverified) }
        if !evidence.completeIndependentCounts { issues.append(.independentCountsMissing) }
        if !evidence.oldStreamEndedAndIsolated { issues.append(.streamIsolationMissing) }
        if !evidence.uniqueDataAndCompletionOwnership { issues.append(.ownershipMissing) }
        if scheme == .c && !evidence.independentChannels { issues.append(.independentChannelsMissing) }
        if !evidence.comparablePerItemRetention { issues.append(.retentionEvidenceMissing) }
        return issues
    }
    public static func plan(evidence: [ProbePerformanceScheme: ProbePerformanceEvidence], cycles: Int = 3) -> ProbePerformancePlan {
        var executable: [ProbePerformanceScheme] = [.a]
        var untested: [ProbePerformanceScheme: [ProbePerformanceGateIssue]] = [:]
        for scheme in [ProbePerformanceScheme.b, .c] {
            let issues = preflight(scheme, evidence: evidence[scheme] ?? .init())
            if issues.isEmpty { executable.append(scheme) } else { untested[scheme] = issues }
        }
        return .init(order: (0..<max(3, cycles)).flatMap { _ in executable }, untested: untested)
    }
    public static func measurement(report: ProbeTimingReport, exclusions: [ProbePerformanceExclusion]) -> ProbePerformanceMeasurement {
        // Keep a known wall even if an unrelated transfer is conflicted. Round
        // eligibility separately rejects report issues; raw evidence is retained.
        let walls = report.stages.filter { $0.scope == .batch && $0.phase == .batchEndToEnd }
        guard walls.count == 1, let wall = walls.first?.interval else {
            return .init(rawWall: nil, excluded: nil, adjusted: nil)
        }
        let clipped = exclusions.filter { $0.kind == .firstSystemAuthorization || $0.kind == .humanWait }
            .compactMap { value -> (Duration, Duration)? in
                let start = max(wall.began, value.range.began), end = min(wall.ended, value.range.ended)
                return end > start ? (start, end) : nil
            }.sorted { $0.0 < $1.0 }
        let excluded = unionDuration(clipped)
        return .init(rawWall: wall.duration, excluded: excluded, adjusted: wall.duration - excluded)
    }
    fileprivate static func unionDuration(_ ranges: [(Duration, Duration)]) -> Duration {
        var merged: [(Duration, Duration)] = []
        for interval in ranges.sorted(by: { $0.0 < $1.0 }) {
            if let last = merged.last, interval.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, interval.1)
            } else { merged.append(interval) }
        }
        return merged.reduce(Duration.zero) { $0 + ($1.1 - $1.0) }
    }
}

public enum ProbePerformanceRoundStatus: Sendable { case complete, failed, notRun }
public enum ProbePerformanceFailure: Equatable, Sendable {
    case operation(ProbeTimingPhase), integrity, retention, mixedStream, catalogChange
}
public struct ProbePerformanceChannelObservation: Sendable {
    public let attempt: UUID
    public let channel: UUID
    public let clock: UUID
    public let ownershipVerified: Bool
    public let provenance: ProbePerformanceProvenance
    public init(attempt: UUID, channel: UUID, clock: UUID, ownershipVerified: Bool,
                provenance: ProbePerformanceProvenance) {
        self.attempt = attempt; self.channel = channel; self.clock = clock
        self.ownershipVerified = ownershipVerified; self.provenance = provenance
    }
}
public enum ProbePerformanceOverlap: Equatable, Sendable {
    case insufficientEvidence, notOverlapping, synthetic(Duration), deviceObservation(Duration)
}
/// Private in-memory reports retain source/copy metadata. Never log or serialize a round.
public struct ProbePerformanceRound: Sendable {
    public let id: UUID
    public let scheme: ProbePerformanceScheme
    public let context: ProbePerformanceContext
    public let provenance: ProbePerformanceProvenance
    public let status: ProbePerformanceRoundStatus
    public let retentionTiming: ProbePerformanceRetentionTiming
    public let timing: ProbeTimingReport
    public let items: [ProbeBatchItemReport]
    public let expectedItemCount: Int
    public let sameSourceBytesVerified: Bool
    public let completeDecodeVerified: Bool
    public let exclusions: [ProbePerformanceExclusion]
    public let failure: ProbePerformanceFailure?
    public let retryCount: Int?
    public let supplements: UUID?
    public let channels: [ProbePerformanceChannelObservation]
    public init(id: UUID = UUID(), scheme: ProbePerformanceScheme, context: ProbePerformanceContext,
                provenance: ProbePerformanceProvenance = .synthetic, status: ProbePerformanceRoundStatus,
                retentionTiming: ProbePerformanceRetentionTiming = .unknown, timing: ProbeTimingReport,
                items: [ProbeBatchItemReport], expectedItemCount: Int, sameSourceBytesVerified: Bool = false,
                completeDecodeVerified: Bool = false, exclusions: [ProbePerformanceExclusion] = [],
                failure: ProbePerformanceFailure? = nil, retryCount: Int? = nil, supplements: UUID? = nil,
                channels: [ProbePerformanceChannelObservation] = []) {
        self.id = id; self.scheme = scheme; self.context = context; self.provenance = provenance
        self.status = status; self.retentionTiming = retentionTiming; self.timing = timing; self.items = items
        self.expectedItemCount = expectedItemCount; self.sameSourceBytesVerified = sameSourceBytesVerified
        self.completeDecodeVerified = completeDecodeVerified; self.exclusions = exclusions; self.failure = failure
        self.retryCount = retryCount; self.supplements = supplements; self.channels = channels
    }
    public var measurement: ProbePerformanceMeasurement { ProbePerformanceExperiment.measurement(report: timing, exclusions: exclusions) }
    // Flags are caller-supplied proof results, never inferred from local IDs.
    // Even all-true input is offline analysis, not authority to operate a card.
    public var validForComparison: Bool {
        guard status == .complete, failure == nil, retentionTiming == .equivalentPerItem,
              sameSourceBytesVerified, completeDecodeVerified,
              expectedItemCount > 0, items.count == expectedItemCount,
              Set(items.map(\.id)).count == expectedItemCount,
              Set(items.map(\.ordinal)) == Set(1...expectedItemCount),
              retryCount.map({ $0 >= 0 }) ?? true,
              let raw = measurement.rawWall, raw > .zero,
              let adjusted = measurement.adjusted, adjusted > .zero,
              timing.batchState == nil || timing.batchState == .completed,
              let wall = wall,
              let baseline = items.first?.observations.first(where: { $0.point == .before })?.snapshot,
              let catalog = try? ProbeAuditRules.catalog(baseline), catalog.count >= expectedItemCount else { return false }
        let itemIDs = Set(items.map(\.id))
        guard Set(timing.transfers.map(\.itemID)).isSubset(of: itemIDs) else { return false }
        var previousReconnect: Duration?
        for item in items.sorted(by: { $0.ordinal < $1.ordinal }) {
            guard item.issue == nil, item.outcome == .downloadSucceeded,
                  case .saved(let copy) = item.report.download, copy.byteCount > 0, !copy.contentDigest.isEmpty,
                  item.observations.count == 3 else { return false }
            let before = item.observations.filter { $0.point == .before }
            let after = item.observations.filter { $0.point == .after }
            let reconnect = item.observations.filter { $0.point == .reconnected }
            guard before.count == 1, after.count == 1, reconnect.count == 1,
                  wall.began <= before[0].at, before[0].at <= after[0].at,
                  after[0].at <= reconnect[0].at, reconnect[0].at <= wall.ended else { return false }
            if scheme == .a, let previousReconnect, before[0].at < previousReconnect { return false }
            previousReconnect = reconnect[0].at
            for observation in item.observations {
                guard observation.issue == nil, let snapshot = observation.snapshot else { return false }
                do { try ProbeAuditRules.check(snapshot, against: baseline) } catch { return false }
            }
            let saved = timing.transfers.filter { $0.itemID == item.id && $0.savedConfirmationAt != nil }
            guard saved.count == 1, let transfer = saved.first,
                  transfer.effectiveBytes == copy.byteCount,
                  let first = transfer.firstEffectiveByteAt, let last = transfer.lastEffectiveByteAt,
                  let savedAt = transfer.savedConfirmationAt, let endedAt = transfer.endedAt,
                  before[0].at <= first, first <= last, last <= savedAt,
                  savedAt <= after[0].at, savedAt <= endedAt, endedAt <= wall.ended,
                  transfer.commandRequestedAt.map({ $0 >= before[0].at && $0 <= first }) ?? true else { return false }
        }
        return true
    }
    private var wall: ProbeMonotonicTimingRange? {
        guard timing.issues.isEmpty else { return nil }
        let values = timing.stages.filter { $0.scope == .batch && $0.phase == .batchEndToEnd }
        return values.count == 1 && values.first?.succeeded != false ? values.first?.interval : nil
    }
    /// The producer must establish physical channel identity, per-block ownership
    /// and a shared comparable clock BEFORE providing these explicit mappings.
    /// This module cannot verify that external proof or promote UUIDs into it.
    public var overlap: ProbePerformanceOverlap {
        guard scheme == .c, status == .complete, failure == nil, let wall,
              timing.transfers.count >= 2, channels.count == timing.transfers.count,
              Set(channels.map(\.attempt)).count == channels.count,
              Set(channels.map(\.channel)).count == channels.count,
              Set(channels.map(\.clock)).count == 1,
              Set(timing.transfers.map(\.itemID)).count == timing.transfers.count,
              Set(channels.map(\.attempt)) == Set(timing.transfers.map(\.id)),
              channels.allSatisfy({ $0.ownershipVerified && $0.provenance == provenance }) else { return .insufficientEvidence }
        var ranges: [(Duration, Duration)] = []
        for transfer in timing.transfers {
            guard let bytes = transfer.effectiveBytes, bytes > 0,
                  let first = transfer.firstEffectiveByteAt, let last = transfer.lastEffectiveByteAt,
                  let saved = transfer.savedConfirmationAt, let ended = transfer.endedAt,
                  wall.began <= first, last > first, last <= saved,
                  saved <= ended, ended <= wall.ended else { return .insufficientEvidence }
            ranges.append((first, last))
        }
        // Pairwise intersections are unioned: triple overlap is not counted three times.
        var intersections: [(Duration, Duration)] = []
        for left in ranges.indices {
            for right in ranges.indices where right > left {
                let start = max(ranges[left].0, ranges[right].0), end = min(ranges[left].1, ranges[right].1)
                if end > start { intersections.append((start, end)) }
            }
        }
        let overlap = ProbePerformanceExperiment.unionDuration(intersections)
        guard overlap > .zero else { return .notOverlapping }
        return provenance == .synthetic ? .synthetic(overlap) : .deviceObservation(overlap)
    }
    // Any unresolved safety contradiction in the immutable history blocks adoption.
    // This analyzer deliberately offers no "clear failure" or automatic retry API.
    fileprivate var unresolvedSafetyIssue: Bool {
        switch failure {
        case .integrity?, .retention?, .mixedStream?, .catalogChange?: return true
        default: break
        }
        guard status != .notRun else { return false }
        for item in items {
            if case .failed(.invalidContent) = item.report.download { return true }
            if case .saved = item.report.download {
                guard sameSourceBytesVerified, completeDecodeVerified,
                      item.report.retention.status == .present, item.issue == nil,
                      item.observations.count == 3,
                      [ProbeAuditPoint.before, .after, .reconnected].allSatisfy({ point in
                          item.observations.filter { $0.point == point }.count == 1
                      }),
                      let baseline = item.observations.first(where: { $0.point == .before })?.snapshot else { return true }
                for observation in item.observations {
                    guard observation.issue == nil, let snapshot = observation.snapshot else { return true }
                    do { try ProbeAuditRules.check(snapshot, against: baseline) } catch { return true }
                }
            }
            if [ProbeBatchIssue.identityChanged, .catalogChanged, .ambiguousOriginal, .reselectRequired].contains(where: { $0 == item.issue }) { return true }
            if item.observations.contains(where: {
                $0.issue == .identityChanged || $0.issue == .catalogChanged
            }) { return true }
        }
        return false
    }
}
public enum ProbePerformanceLedgerIssue: Error, Equatable, Sendable {
    case duplicateRound, contextChanged, wrongSchemeOrder, provenanceChanged, invalidSupplement
}
public struct ProbePerformanceSchemeSummary: Sendable {
    public let validRounds: Int
    public let rawMedian: Duration?
    public let adjustedMedian: Duration?
    public let failedRounds: Int
    public let untestedRounds: Int
}
public enum ProbePerformanceRecommendation: Equatable, Sendable {
    case retainA, syntheticThresholdMet, considerForSeparateDecision
}
public struct ProbePerformanceComparison: Sendable {
    public let recommendation: ProbePerformanceRecommendation
    public let savingFraction: Double?
    public let provenance: ProbePerformanceProvenance
}
public struct ProbePerformanceLedger: Sendable {
    public let context: ProbePerformanceContext
    public let provenance: ProbePerformanceProvenance
    public let plan: ProbePerformancePlan
    public private(set) var rounds: [ProbePerformanceRound] = []
    public init(context: ProbePerformanceContext, provenance: ProbePerformanceProvenance = .synthetic,
                evidence: [ProbePerformanceScheme: ProbePerformanceEvidence] = [:]) {
        self.context = context; self.provenance = provenance
        self.plan = ProbePerformanceExperiment.plan(evidence: evidence)
    }
    public mutating func append(_ round: ProbePerformanceRound) throws {
        // Validate before mutation: rejection never consumes an alternating slot.
        guard !rounds.contains(where: { $0.id == round.id }) else { throw ProbePerformanceLedgerIssue.duplicateRound }
        guard round.context == context else { throw ProbePerformanceLedgerIssue.contextChanged }
        guard round.provenance == provenance else { throw ProbePerformanceLedgerIssue.provenanceChanged }
        let cycle = ProbePerformanceScheme.allCases.filter { plan.order.contains($0) }
        guard round.scheme == cycle[rounds.count % cycle.count] else { throw ProbePerformanceLedgerIssue.wrongSchemeOrder }
        if let supplement = round.supplements {
            guard let original = rounds.first(where: { $0.id == supplement }),
                  original.scheme == round.scheme, original.status != .complete else { throw ProbePerformanceLedgerIssue.invalidSupplement }
        }
        rounds.append(round)
    }
    public func summary(_ scheme: ProbePerformanceScheme) -> ProbePerformanceSchemeSummary {
        let selected = rounds.filter { $0.scheme == scheme }
        let valid = selected.filter(\.validForComparison)
        return .init(validRounds: valid.count,
            rawMedian: median(valid.compactMap { $0.measurement.rawWall }),
            adjustedMedian: median(valid.compactMap { $0.measurement.adjusted }),
            failedRounds: selected.filter { $0.status == .failed }.count,
            untestedRounds: selected.filter { $0.status == .notRun }.count)
    }
    private func median(_ values: [Duration]) -> Duration? {
        guard values.count >= 3 else { return nil }
        let sorted = values.sorted(), middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : sorted[middle - 1] + (sorted[middle] - sorted[middle - 1]) / 2
    }
    public func compare(_ candidate: ProbePerformanceScheme) -> ProbePerformanceComparison {
        let keep = ProbePerformanceComparison(recommendation: .retainA, savingFraction: nil, provenance: provenance)
        guard candidate != .a, plan.untested[candidate] == nil,
              !rounds.contains(where: \.unresolvedSafetyIssue),
              let baseline = summary(.a).adjustedMedian, baseline > .zero,
              let proposed = summary(candidate).adjustedMedian, proposed > .zero else { return keep }
        // A fixed sample-group label is an explicit caller attestation. Reject a
        // contradictory sample count even if the same label was mistakenly reused.
        let eligible = rounds.filter { ($0.scheme == .a || $0.scheme == candidate) && $0.validForComparison }
        guard Set(eligible.map(\.expectedItemCount)).count == 1,
              let source = eligible.first?.items.first?.observations.first(where: { $0.point == .before })?.snapshot else { return keep }
        for round in eligible {
            for item in round.items {
                guard let observed = item.observations.first(where: { $0.point == .before })?.snapshot else { return keep }
                do { try ProbeAuditRules.check(observed, against: source) } catch { return keep }
            }
        }
        if candidate == .c {
            guard eligible.filter({ $0.scheme == .c }).allSatisfy({ round in
                switch (provenance, round.overlap) {
                case (.synthetic, .synthetic(_)), (.deviceObservation, .deviceObservation(_)): return true
                default: return false
                }
            }) else { return keep }
        }
        func seconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        }
        let ratio = seconds(proposed) / seconds(baseline)
        guard ratio.isFinite, ratio > 0 else { return keep }
        let recommendation: ProbePerformanceRecommendation = ratio <= 0.8
            ? (provenance == .synthetic ? .syntheticThresholdMet : .considerForSeparateDecision) : .retainA
        return .init(recommendation: recommendation, savingFraction: 1 - ratio, provenance: provenance)
    }
}
