import Foundation
import KoeProtocol

public actor RecordingListing: ListProviding {
    private let sessions: any SessionProviding
    private let adapter: any ListingAdapter
    private let inventory: any CandidateInventory
    private let configuration: ListingConfiguration
    private var reading = false
    private var revision: UInt64 = 0
    private var lastResult: ListingReadResult?

    public init(sessions: any SessionProviding, adapter: any ListingAdapter,
                inventory: any CandidateInventory = SuppliedCandidateInventory(),
                configuration: ListingConfiguration = ListingConfiguration()) {
        self.sessions = sessions; self.adapter = adapter
        self.inventory = inventory; self.configuration = configuration
    }

    public func invalidate() { revision &+= 1; lastResult = nil }
    public func currentResult() -> ListingReadResult? { lastResult }

    public func refresh() async throws -> ListingReadResult {
        guard !reading else { throw ListingFailure.busy }
        reading = true
        revision &+= 1
        let operation = revision
        lastResult = nil
        defer { reading = false }
        let session = try await sessions.currentSession()
        var total: Int?
        var entries: [RecordingEntry] = []
        var covered: [ClosedRange<Int>] = []
        var failure: ListingFailure?
        do {
            guard (1...ReceiveLimits.maximumWindowCount).contains(configuration.windowSize), configuration.responseTimeout > .zero else {
                throw ListingFailure.invalidConfiguration
            }
            let count = try await checkedCount(session, operation: operation)
            total = count
            // Stable, independently bound zero counts confirm an empty card. A
            // missing/timeout response never supplies a zero and cannot reach here.
            if count == 0 {
                _ = try await checkedCount(session, operation: operation, expected: count)
            } else {
                var start = 1
                while start <= count {
                    let end = min(count, start + configuration.windowSize - 1)
                    let range = start...end
                    let request = ListingWindowRequest(binding: ListingRequest(session: session), range: range)
                    try await verify(session, operation: operation)
                    let adapter = self.adapter
                    let reply = try await listingDeadline(configuration.responseTimeout) { try await adapter.window(request) }
                    try await verify(session, operation: operation)
                    guard reply.request == request else { throw ListingFailure.staleResponse }
                    guard reply.windowEnded else { throw ListingFailure.unfinishedWindow }
                    let page = try ListResponse.decodeWindow(notifications: reply.notifications, range: range, previous: entries)
                    for entry in page {
                        guard !entries.contains(where: { $0.originalName == entry.originalName || $0.index == entry.index }) else {
                            throw ListingFailure.protocolFailure(.invalidList)
                        }
                    }
                    _ = try await checkedCount(session, operation: operation, expected: count)
                    entries += page
                    covered.append(range)
                    start = end + 1
                }
            }
            try await verify(session, operation: operation)
        } catch let error as ListingFailure { failure = error }
        catch let error as ProtocolFailure { failure = .protocolFailure(error) }
        catch is CancellationError { failure = .invalidated }
        catch { failure = .transportFailure }
        let completeness: ListCompleteness = failure == nil ? .complete : (entries.isEmpty ? .unknown : .partial)
        let result = ListingReadResult(snapshot: ListSnapshot(session: session, independentCount: total,
            entries: entries, coveredRanges: covered, completeness: completeness), failure: failure)
        if operation == revision { lastResult = result }
        return result
    }

    public func snapshot() async throws -> ListSnapshot {
        let result = try await refresh()
        guard result.isDownloadReady else { throw result.failure ?? ListingFailure.unverifiedIdentity }
        guard !reading, lastResult?.snapshot == result.snapshot else { throw ListingFailure.invalidated }
        return result.snapshot
    }

    public func revalidate(_ expected: ListSnapshot) async throws -> ListSnapshot {
        guard plausible(expected) else { throw ListingFailure.incomplete }
        let current = try await snapshot()
        guard !reading, lastResult?.snapshot == current else { throw ListingFailure.invalidated }
        guard current.session.identity == expected.session.identity else { throw ListingFailure.sessionChanged }
        guard current.independentCount == expected.independentCount,
              Set(current.entries.map(RecordingMetadata.init)) == Set(expected.entries.map(RecordingMetadata.init)) else {
            throw ListingFailure.selectionChanged
        }
        return current
    }

    // Candidate lookup is descriptive. Only prepareSelection re-reads and revalidates
    // the full list; neither method sends a download or manages persistent user edits.
    public func candidate(for entry: RecordingEntry) async throws -> CandidateMatch {
        let resolved = try await resolveCandidate(entry)
        guard revision == resolved.operation, !reading else { throw ListingFailure.invalidated }
        return resolved.match
    }

    public func prepareSelection(_ entry: RecordingEntry, forceDownload: Bool = false) async throws -> ListingSelection {
        guard let result = lastResult, result.isDownloadReady, !reading else { throw ListingFailure.incomplete }
        _ = try await revalidate(result.snapshot)
        let resolved = try await resolveCandidate(entry)
        guard revision == resolved.operation, !reading else { throw ListingFailure.invalidated }
        let needsDownload: Bool
        switch resolved.match {
        case .none: needsDownload = true
        case .candidate(let copy): needsDownload = forceDownload || copy.state != .verified
        case .ambiguous: throw ListingFailure.ambiguousCandidate
        }
        return ListingSelection(entry: resolved.entry, source: resolved.session.identity, candidate: resolved.match,
            downloadRequired: needsDownload, preserveExistingUserEdits: true, restoreDeletedUserEdits: false,
            keepSourceIndependent: true, retainNewIfCandidateUnavailable: true)
    }

    private func resolveCandidate(_ entry: RecordingEntry) async throws -> (entry: RecordingEntry, session: SessionContext, match: CandidateMatch, operation: UInt64) {
        guard let result = lastResult, result.isDownloadReady, !reading else { throw ListingFailure.incomplete }
        let operation = revision
        let session = result.snapshot.session
        try await verify(session, operation: operation)
        let matches = result.snapshot.entries.filter { RecordingMetadata($0) == RecordingMetadata(entry) }
        guard matches.count == 1, let current = matches.first else { throw ListingFailure.selectionChanged }
        let inventory = self.inventory
        let copies = try await listingDeadline(configuration.responseTimeout) { try await inventory.copies() }
        try await verify(session, operation: operation)
        let candidates = copies.filter { $0.sourceIdentity == session.identity && RecordingMetadata($0.entry) == RecordingMetadata(current) }
        let match: CandidateMatch
        if candidates.isEmpty { match = .none }
        else if candidates.count == 1, let copy = candidates.first { match = .candidate(copy) }
        else { match = .ambiguous(candidates) }
        return (current, session, match, operation)
    }

    private func plausible(_ snapshot: ListSnapshot) -> Bool {
        guard snapshot.completeness == .complete, let count = snapshot.independentCount,
              (0...ReceiveLimits.maximumListCount).contains(count), snapshot.entries.count == count,
              snapshot.coveredRanges.count <= count,
              snapshot.coveredRanges.allSatisfy({ $0.lowerBound >= 1 && $0.upperBound <= count && $0.count <= ReceiveLimits.maximumWindowCount }) else { return false }
        let expected = count == 0 ? Set<String>() : Set((1...count).map(String.init))
        return Set(snapshot.entries.map(\.index)) == expected &&
            Set(snapshot.coveredRanges.flatMap(Array.init).map(String.init)) == expected
    }

    private func verify(_ session: SessionContext, operation: UInt64) async throws {
        guard revision == operation, !Task.isCancelled else { throw ListingFailure.invalidated }
        do { try await sessions.verify(session) }
        catch { throw ListingFailure.sessionChanged }
        guard revision == operation, !Task.isCancelled else { throw ListingFailure.invalidated }
    }

    private func checkedCount(_ session: SessionContext, operation: UInt64, expected: Int? = nil) async throws -> Int {
        try await verify(session, operation: operation)
        let request = ListingRequest(session: session)
        let adapter = self.adapter
        let reply = try await listingDeadline(configuration.responseTimeout) { try await adapter.independentCount(request) }
        try await verify(session, operation: operation)
        guard reply.request == request else { throw ListingFailure.staleResponse }
        guard let count = reply.count else { throw ListingFailure.unknownCount }
        guard (0...ReceiveLimits.maximumListCount).contains(count) else { throw ListingFailure.countLimit }
        if let expected, expected != count { throw ListingFailure.countChanged }
        return count
    }
}

// Adapters must cooperate with cancellation; this races an injectable operation
// against a real monotonic deadline without wall-clock sleeps or device access.
private func listingDeadline<T: Sendable>(_ timeout: Duration,
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await ContinuousClock().sleep(for: timeout)
            throw ProtocolFailure.timeout
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw ProtocolFailure.timeout }
        return result
    }
}


private struct RecordingMetadata: Hashable {
    let name: String
    let normalizedTime: String
    let byteCount: UInt64
    init(_ entry: RecordingEntry) {
        name = entry.originalName; normalizedTime = entry.recordedTime; byteCount = entry.byteCount
    }
}
