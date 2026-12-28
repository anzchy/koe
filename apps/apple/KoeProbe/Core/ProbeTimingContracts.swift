import Foundation
import KoeDownload

// Optional native hook. The coordinator sets an opaque item/attempt scope before
// calling a provider; providers may record their actual discovery/auth/connection
// stages in the SAME recorder/clock. No phase is synthesized when unimplemented.
public protocol ProbeTimingContext: Sendable {
    func useTimingScope(_ scope: ProbeTimingScope) async
}

// Optional producer evidence. Nil is not a command timestamp. A provider must
// sample the shared clock at the transport's actual submission confirmation.
// Mapping is optional for arbitrary injected clocks. Without a mapping from the
// transport's synchronous submit instant, command timing remains unmeasured.
public protocol ProbeSubmissionTimeSource: DownloadClock {
    func submissionTime(at moment: ContinuousClock.Instant) async -> Duration?
}
public struct ProbeMonotonicTimingClock: ProbeSubmissionTimeSource {
    private let origin = ContinuousClock.now
    public init() {}
    public func elapsed() async -> Duration { origin.duration(to: .now) }
    public func sleep(until deadline: Duration) async throws { try await ContinuousClock().sleep(until: origin.advanced(by: deadline)) }
    public func submissionTime(at moment: ContinuousClock.Instant) async -> Duration? {
        let value = origin.duration(to: moment); return value >= .zero ? value : nil
    }
}
public protocol ProbeCommandTimingProviding: Sendable {
    func commandSubmissionTime(for attempt: UUID) async -> Duration?
}

public enum ProbeTimingObservation: String, Equatable, Sendable { case measured, notOccurred, notMeasured }
// Legacy begin() can include connection/authentication. Only an explicit
// commandSubmission marker authorizes command-to-saved / first-byte metrics.
public enum ProbeTimingRequestBoundary: String, Equatable, Sendable { case unverifiedSourceBegin, commandSubmission }
public enum ProbeTimingPhase: String, CaseIterable, Hashable, Sendable {
    case queued, discovery, authorizationWait, connection, authentication, listRead
    case firstByteWait, receiving, validationAndSave, retentionReview, reconnect, requestToSaved, batchEndToEnd
    case manualPause, itemEndToEnd
    // These ranges enclose child stages. Never add them to those child ranges.
    public var includesNestedStages: Bool {
        switch self { case .queued, .listRead, .retentionReview, .reconnect, .requestToSaved, .batchEndToEnd, .itemEndToEnd: true; default: false }
    }
}
public enum ProbeTimingScope: Equatable, Hashable, Sendable { case batch, item(UUID), attempt(UUID) }
public struct ProbeTimingInterval: Equatable, Sendable {
    public let id: UUID
    public let scope: ProbeTimingScope
    public let phase: ProbeTimingPhase
    public let began: Duration
    public let ended: Duration
    public let succeeded: Bool?
    public let observation: ProbeTimingObservation
    public let requestBoundary: ProbeTimingRequestBoundary
    // For a notOccurred/notMeasured marker, began/ended are a decision anchor,
    // not a fabricated zero-duration measurement. Reports expose no interval.
    public var duration: Duration? {
        guard observation == .measured,
              ![ProbeTimingPhase.firstByteWait, .requestToSaved].contains(phase) || requestBoundary == .commandSubmission else { return nil }
        return ended - began
    }
    public init(id: UUID = UUID(), scope: ProbeTimingScope, phase: ProbeTimingPhase, began: Duration, ended: Duration, succeeded: Bool? = nil,
                observation: ProbeTimingObservation = .measured, requestBoundary: ProbeTimingRequestBoundary = .unverifiedSourceBegin) {
        self.observation = observation; self.requestBoundary = requestBoundary
        self.succeeded = succeeded
        self.id = id; self.scope = scope; self.phase = phase; self.began = began; self.ended = ended
    }
}
public struct ProbeTransferTiming: Equatable, Sendable {
    public let id: UUID
    public let requestBoundary: ProbeTimingRequestBoundary
    public let itemID: UUID
    public let requestedAt: Duration
    public let firstEffectiveByteAt: Duration?
    public let lastEffectiveByteAt: Duration?
    public let savedAt: Duration?
    public let endedAt: Duration
    public let effectiveBytes: UInt64
    public init(id: UUID = UUID(), itemID: UUID, requestedAt: Duration, firstEffectiveByteAt: Duration?, lastEffectiveByteAt: Duration?,
                savedAt: Duration?, endedAt: Duration, effectiveBytes: UInt64,
                requestBoundary: ProbeTimingRequestBoundary = .unverifiedSourceBegin) {
        self.id = id; self.requestBoundary = requestBoundary; self.itemID = itemID; self.requestedAt = requestedAt
        self.firstEffectiveByteAt = firstEffectiveByteAt; self.lastEffectiveByteAt = lastEffectiveByteAt
        self.savedAt = savedAt; self.endedAt = endedAt; self.effectiveBytes = effectiveBytes
    }
    // Validated byte-accounting observation boundaries, not hardware radio timestamps.
    // savedAt is the core saved-report confirmation AFTER the end/isolation barrier;
    // request-to-saved rates include that confirmation, not an invented fsync instant.
    public var receivingBytesPerSecond: Double? {
        guard let a = firstEffectiveByteAt, let b = lastEffectiveByteAt else { return nil }
        return ProbeTimingMath.rate(bytes: effectiveBytes, began: a, ended: b)
    }
    public var requestToSavedBytesPerSecond: Double? {
        guard requestBoundary == .commandSubmission, let savedAt, endedAt >= savedAt,
              firstEffectiveByteAt.map({ $0 >= requestedAt }) ?? true,
              lastEffectiveByteAt.map({ $0 <= savedAt }) ?? true else { return nil }
        return ProbeTimingMath.rate(bytes: effectiveBytes, began: requestedAt, ended: savedAt)
    }
}
public enum ProbeTimingMath {
    public static func rate(bytes: UInt64, began: Duration, ended: Duration) -> Double? {
        guard bytes > 0, began >= .zero, ended > began else { return nil }
        let value = (ended - began).components
        let seconds = Double(value.seconds) + Double(value.attoseconds) / 1e18
        guard seconds > 0, seconds.isFinite else { return nil }
        let rate = Double(bytes) / seconds
        return rate.isFinite ? rate : nil
    }
}
public actor ProbeTimingRecorder {
    private let clock: any DownloadClock
    private var intervals: [ProbeTimingInterval] = []
    private var transfers: [ProbeTransferTiming] = []
    private var associations: [UUID: UUID] = [:]
    public init(clock: any DownloadClock) { self.clock = clock }
    public func now() async -> Duration { await clock.elapsed() }
    public func submissionTime(at moment: ContinuousClock.Instant) async -> Duration? {
        guard let mapped = clock as? any ProbeSubmissionTimeSource else { return nil }
        return await mapped.submissionTime(at: moment)
    }
    // Feed native discovery/authorization/connection/authentication timestamps
    // explicitly using the same monotonic clock. Missing phases remain missing,
    // not fabricated as zero. A shared stage id can only be recorded once.
    public func record(_ interval: ProbeTimingInterval) throws {
        guard interval.began >= .zero, interval.ended >= interval.began,
              interval.observation == .measured || interval.began == interval.ended else { throw ProbeBatchIssue.invalidTiming }
        if let prior = intervals.first(where: { $0.id == interval.id }) {
            guard prior == interval else { throw ProbeBatchIssue.invalidTiming }; return
        }
        intervals.append(interval)
    }
    public func records() -> [ProbeTimingInterval] { intervals }
    public func transferRecords() -> [ProbeTransferTiming] { transfers }
    public func attempts() -> [UUID: UUID] { associations }
    public func connectionCounts() -> (attempts: Int, failed: Int?)? {
        let samples = intervals.filter { $0.phase == .connection }
        guard !samples.isEmpty, !samples.contains(where: { $0.observation == .notMeasured }) else { return nil }
        let measured = samples.filter { $0.observation == .measured }
        return (measured.count, measured.allSatisfy { $0.succeeded != nil } ? measured.filter { $0.succeeded == false }.count : nil)
    }
    func associate(attempt: UUID, item: UUID) { associations[attempt] = item }
    func append(_ transfer: ProbeTransferTiming) { transfers.append(transfer) }
}

// Version 1 UI/report contract. Prefer nativeTimingReport() over interpreting
// provisional raw begin() timestamps. Collector completion is a separate stage.
// These value types deliberately cannot carry a
// SessionContext, RecordingEntry, LocalCopy, URL, serial, filename or credential.
// Empty arrays/nil mean NOT MEASURED, never "the phase did not occur".
public struct ProbeMonotonicTimingRange: Equatable, Sendable {
    public let began: Duration
    public let ended: Duration
    public var duration: Duration { ended - began }
    public init(began: Duration, ended: Duration) throws {
        guard began >= .zero, ended >= began else { throw ProbeBatchIssue.invalidTiming }
        self.began = began; self.ended = ended
    }
}
public struct ProbeTimingRates: Equatable, Sendable {
    // B/s, not KB/s. A nil value must be rendered as unmeasured/hidden.
    public let receivingBytesPerSecond: Double?
    public let requestToSavedBytesPerSecond: Double?
    public let endToEndBytesPerSecond: Double?
    public init(receivingBytesPerSecond: Double? = nil, requestToSavedBytesPerSecond: Double? = nil, endToEndBytesPerSecond: Double? = nil) {
        func finite(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
        self.receivingBytesPerSecond = finite(receivingBytesPerSecond)
        self.requestToSavedBytesPerSecond = finite(requestToSavedBytesPerSecond)
        self.endToEndBytesPerSecond = finite(endToEndBytesPerSecond)
    }
}
public struct ProbeTimingStageReport: Equatable, Sendable {
    public let id: UUID
    public let scope: ProbeTimingScope
    public let phase: ProbeTimingPhase
    public let observation: ProbeTimingObservation
    public let interval: ProbeMonotonicTimingRange?
    public let succeeded: Bool?
    public var includesNestedStages: Bool { phase.includesNestedStages }
}
public struct ProbeTimingScopeReport: Equatable, Sendable {
    public let scope: ProbeTimingScope
    public let ordinal: Int?
    // Receiving/request-to-saved are saved-attempt summaries, not live or
    // failed-attempt throughput. Raw attempt rates remain in report.transfers.
    // End-to-end keeps its independent existing wall-clock definition.
    public let rates: ProbeTimingRates
    public let connectionCount: Int?
    public let failedConnectionCount: Int?
    public let phases: [ProbeTimingPhase: ProbeTimingObservation]
    public func observation(for phase: ProbeTimingPhase) -> ProbeTimingObservation { phases[phase] ?? .notMeasured }
}
public struct ProbeTimingTransferReport: Equatable, Sendable {
    public let id: UUID
    public let itemID: UUID
    public let effectiveBytes: UInt64?
    public let requestBoundary: ProbeTimingRequestBoundary
    public let commandRequestedAt: Duration?
    public let firstEffectiveByteAt: Duration?
    public let lastEffectiveByteAt: Duration?
    public let savedConfirmationAt: Duration?
    public let endedAt: Duration?
    public let firstByteWait: Duration?
    public let rates: ProbeTimingRates
}
public enum ProbeTimingReportIssue: String, Equatable, Hashable, Sendable { case conflictingStage, conflictingTransfer, invalidInterval }

public struct ProbeTimingReport: Equatable, Sendable {
    public let schemaVersion = 1
    public let batchState: ProbeBatchState?
    public let batch: ProbeTimingScopeReport
    public let items: [ProbeTimingScopeReport]
    public let stages: [ProbeTimingStageReport]
    public let transfers: [ProbeTimingTransferReport]
    public let issues: [ProbeTimingReportIssue]
    public let attemptItems: [UUID: UUID]
    // End-to-end ends at the last planned retention completion, including earlier
    // human pauses; a later UI acknowledgement cannot extend that boundary.
    // manualPause remains notMeasured until a collector actually records it.
    public let endToEndIncludesManualPauses = true
    // Inclusive list/reconnect/review/request/wall stages overlap their children.
    // Never add inclusive and child durations to derive an end-to-end duration.
    public let stageDurationsAreNotAdditive = true
    public static var notMeasured: ProbeTimingReport { .init(intervals: [], transfers: []) }

    public init(intervals: [ProbeTimingInterval], transfers rawTransfers: [ProbeTransferTiming],
                snapshot: ProbeBatchSnapshot? = nil, attemptItems: [UUID: UUID] = [:]) {
        self.attemptItems = attemptItems
        var notes: [ProbeTimingReportIssue] = []
        var intervalIDs: [UUID: ProbeTimingInterval] = [:], intervalOrder: [UUID] = []
        var conflicted: Set<UUID> = []
        for value in intervals {
            if let old = intervalIDs[value.id] {
                if old != value { conflicted.insert(value.id) }
            } else { intervalIDs[value.id] = value; intervalOrder.append(value.id) }
        }
        if !conflicted.isEmpty { notes.append(.conflictingStage) }
        let stages = intervalOrder.compactMap { id -> ProbeTimingStageReport? in
            guard let value = intervalIDs[id] else { return nil }
            let range = try? ProbeMonotonicTimingRange(began: value.began, ended: value.ended)
            let invalid = range == nil || (value.observation != .measured && value.began != value.ended)
            if invalid { notes.append(.invalidInterval) }
            let commandDependent = value.phase == .firstByteWait || value.phase == .requestToSaved
            let state: ProbeTimingObservation = conflicted.contains(id) || invalid ||
                (commandDependent && value.requestBoundary != .commandSubmission) ? .notMeasured : value.observation
            return ProbeTimingStageReport(id: id, scope: value.scope, phase: value.phase,
                observation: state, interval: state == .measured ? range : nil, succeeded: value.succeeded)
        }
        var transferIDs: [UUID: ProbeTransferTiming] = [:], transferOrder: [UUID] = [], badTransfers: Set<UUID> = []
        // Both scope summaries describe successfully saved transfer attempts.
        // savedAt is the core validated-save confirmation, not final item state:
        // a failed attempt and a later saved retry share an item but not a save.
        // Establish eligibility BEFORE sanitizing conflicts/invalid intervals so
        // an otherwise eligible bad record cannot disappear from the denominator.
        var savedTransferIDs: Set<UUID> = []
        var transferOwners: [UUID: Set<UUID>] = [:]
        for value in rawTransfers {
            if value.savedAt != nil { savedTransferIDs.insert(value.id) }
            transferOwners[value.id, default: []].insert(value.itemID)
            if let old = transferIDs[value.id] {
                if old != value { badTransfers.insert(value.id) }
            } else { transferIDs[value.id] = value; transferOrder.append(value.id) }
        }
        if !badTransfers.isEmpty { notes.append(.conflictingTransfer) }
        let cleanTransfers = transferOrder.compactMap { id -> ProbeTimingTransferReport? in
            guard let value = transferIDs[id] else { return nil }
            func valid(_ time: Duration?) -> Duration? { time.flatMap { $0 >= .zero ? $0 : nil } }
            func ordered(_ first: Duration?, _ second: Duration?) -> Bool {
                guard let first, let second else { return true }; return first <= second
            }
            let times: [Duration?] = [value.requestedAt, value.firstEffectiveByteAt, value.lastEffectiveByteAt, value.savedAt, value.endedAt]
            let invalid = times.compactMap { $0 }.contains(where: { $0 < .zero }) ||
                !ordered(value.firstEffectiveByteAt, value.lastEffectiveByteAt) || !ordered(value.lastEffectiveByteAt, value.savedAt) ||
                !ordered(value.lastEffectiveByteAt, value.endedAt) || !ordered(value.savedAt, value.endedAt) ||
                (value.requestBoundary == .commandSubmission && (!ordered(value.requestedAt, value.firstEffectiveByteAt) || !ordered(value.requestedAt, value.savedAt)))
            if invalid { notes.append(.invalidInterval) }
            let bad = badTransfers.contains(id) || invalid
            let requested = !bad && value.requestBoundary == .commandSubmission ? valid(value.requestedAt) : nil
            let first = bad ? nil : valid(value.firstEffectiveByteAt), last = bad ? nil : valid(value.lastEffectiveByteAt)
            let saved = bad ? nil : valid(value.savedAt), end = bad ? nil : valid(value.endedAt)
            let receiving = !bad && first != nil && last != nil ? ProbeTimingMath.rate(bytes: value.effectiveBytes, began: first!, ended: last!) : nil
            let requestRate = requested != nil && saved != nil && end != nil && saved! <= end! ? ProbeTimingMath.rate(bytes: value.effectiveBytes, began: requested!, ended: saved!) : nil
            let wait = requested != nil && first != nil && first! >= requested! ? first! - requested! : nil
            return ProbeTimingTransferReport(id: id, itemID: value.itemID, effectiveBytes: bad ? nil : value.effectiveBytes,
                requestBoundary: value.requestBoundary, commandRequestedAt: requested, firstEffectiveByteAt: first,
                lastEffectiveByteAt: last, savedConfirmationAt: saved, endedAt: end, firstByteWait: wait,
                rates: ProbeTimingRates(receivingBytesPerSecond: receiving, requestToSavedBytesPerSecond: requestRate))
        }
        func belongs(_ scope: ProbeTimingScope, to item: UUID) -> Bool {
            switch scope { case .item(let id): id == item; case .attempt(let id): attemptItems[id] == item; case .batch: false }
        }
        let expectedSavedItems = Set(snapshot?.progress.items.filter { $0.state == .saved }.map(\.id) ?? [])
        func aggregate(_ values: [ProbeTimingTransferReport], request: Bool, expectedItems: Set<UUID>) -> Double? {
            let eligible = values.filter { savedTransferIDs.contains($0.id) }
            guard !eligible.isEmpty else { return nil }
            let evidencedItems = Set(eligible.flatMap { Array(transferOwners[$0.id] ?? []) })
            // A snapshot-confirmed saved item with no saved-attempt evidence is
            // missing data, not a failed attempt that may be silently excluded.
            guard expectedItems.isSubset(of: evidencedItems) else { return nil }
            // Numerator: validated effective bytes of saved attempts only, once
            // per attempt id (not disk-content deduplication). Failed receiving
            // bytes/times remain in report.transfers/stages/counts, not here.
            // Denominators: sum valid receiving intervals, or sum command-submit
            // to saved-confirmation intervals. Never average per-attempt rates.
            var bytes: UInt64 = 0, seconds = 0.0
            for value in eligible {
                guard let effective = value.effectiveBytes else { return nil }
                let begin = request ? value.commandRequestedAt : value.firstEffectiveByteAt
                let end = request ? value.savedConfirmationAt : value.lastEffectiveByteAt
                guard let begin, let end, end > begin,
                      (request ? value.rates.requestToSavedBytesPerSecond : value.rates.receivingBytesPerSecond) != nil else { return nil }
                let sum = bytes.addingReportingOverflow(effective); guard !sum.overflow else { return nil }; bytes = sum.partialValue
                let duration = (end - begin).components
                seconds += Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            }
            guard bytes > 0, seconds > 0, seconds.isFinite else { return nil }
            let rate = Double(bytes) / seconds; return rate.isFinite ? rate : nil
        }
        func makeScope(_ scope: ProbeTimingScope, ordinal: Int?, stages selected: [ProbeTimingStageReport], transfers: [ProbeTimingTransferReport], wallRate: Double?) -> ProbeTimingScopeReport {
            var phases: [ProbeTimingPhase: ProbeTimingObservation] = [:]
            for phase in ProbeTimingPhase.allCases {
                let samples = selected.filter { $0.phase == phase }
                if samples.isEmpty || samples.contains(where: { $0.observation == .notMeasured }) { phases[phase] = .notMeasured }
                else { phases[phase] = samples.contains(where: { $0.observation == .measured }) ? .measured : .notOccurred }
            }
            let connections = selected.filter { $0.phase == .connection }
            let uncertain = connections.isEmpty || connections.contains { $0.observation == .notMeasured }
            let measured = connections.filter { $0.observation == .measured }
            let count = uncertain ? nil : measured.count
            let failures = !uncertain && measured.allSatisfy({ $0.succeeded != nil }) ? measured.filter { $0.succeeded == false }.count : nil
            let expected: Set<UUID>
            switch scope {
            case .batch: expected = expectedSavedItems
            case .item(let id): expected = expectedSavedItems.contains(id) ? [id] : []
            case .attempt: expected = []
            }
            return ProbeTimingScopeReport(scope: scope, ordinal: ordinal,
                rates: ProbeTimingRates(receivingBytesPerSecond: aggregate(transfers, request: false, expectedItems: expected), requestToSavedBytesPerSecond: aggregate(transfers, request: true, expectedItems: expected), endToEndBytesPerSecond: wallRate),
                connectionCount: count, failedConnectionCount: failures, phases: phases)
        }
        self.batchState = snapshot?.state
        self.batch = makeScope(.batch, ordinal: nil, stages: stages, transfers: cleanTransfers, wallRate: snapshot?.endToEndBytesPerSecond)
        var itemIDs = snapshot?.progress.items.map(\.id) ?? []
        for value in cleanTransfers where !itemIDs.contains(value.itemID) { itemIDs.append(value.itemID) }
        // Conflicting ids may claim multiple item owners. Keep every affected
        // saved claimant visible and fail its summary closed, rather than using
        // whichever duplicate happened to appear first.
        for value in rawTransfers where savedTransferIDs.contains(value.id) && !itemIDs.contains(value.itemID) { itemIDs.append(value.itemID) }
        for value in stages {
            let item: UUID?
            switch value.scope { case .item(let id): item = id; case .attempt(let id): item = attemptItems[id]; case .batch: item = nil }
            if let item, !itemIDs.contains(item) { itemIDs.append(item) }
        }
        self.items = itemIDs.map { id in
            // Item end-to-end requires its own explicit interval. No inference
            // from a queue wait, a reconnect point, or another item's wall time.
            let ownStages = stages.filter { belongs($0.scope, to: id) }
            let wall = ownStages.filter { $0.phase == .itemEndToEnd && $0.observation == .measured && $0.succeeded == true }
            let savedBytes = snapshot?.progress.items.first(where: { $0.id == id && $0.state == .saved })?.received
            let itemWall = wall.count == 1 && savedBytes != nil ? ProbeTimingMath.rate(bytes: savedBytes!, began: wall[0].interval!.began, ended: wall[0].interval!.ended) : nil
            return makeScope(.item(id), ordinal: snapshot?.progress.items.firstIndex(where: { $0.id == id }).map { $0 + 1 },
                stages: ownStages, transfers: cleanTransfers.filter {
                    $0.itemID == id || (savedTransferIDs.contains($0.id) && transferOwners[$0.id]?.contains(id) == true)
                }, wallRate: itemWall)
        }
        self.stages = stages; self.transfers = cleanTransfers; self.issues = notes.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}
