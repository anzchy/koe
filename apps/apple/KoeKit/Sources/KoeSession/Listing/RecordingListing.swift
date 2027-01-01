import Foundation
import KoeProtocol

// ListProviding boundary errors are always ListingFailure: protocol/calendar errors
// map to protocolFailure, SessionProviding failures to sessionChanged, cancellation
// to invalidated. Inventory execution failures/timeouts have independent cases.
public actor RecordingListing: ListProviding {
    private let sessions: any SessionProviding
    private let adapter: any ListingAdapter
    private let inventory: any CandidateInventory
    private let configuration: ListingConfiguration
    private var reading = false
    private var revision: UInt64 = 0
    private var lastResult: ListingReadResult?
    private var userSnapshot: ListSnapshot?
    private var viewID: UUID?

    public init(sessions: any SessionProviding, adapter: any ListingAdapter,
                inventory: any CandidateInventory = SuppliedCandidateInventory(),
                configuration: ListingConfiguration = ListingConfiguration()) {
        self.sessions = sessions; self.adapter = adapter
        self.inventory = inventory; self.configuration = configuration
    }

    public func invalidate() { revision &+= 1; lastResult = nil; userSnapshot = nil; viewID = nil }
    public func currentResult() -> ListingReadResult? { lastResult }

    // Explicit read/view action. Validation below never invokes this publishing path.
    public func refresh() async throws -> ListingReadResult { try await read(publishUserView: true) }

    private func read(publishUserView: Bool) async throws -> ListingReadResult {
        guard !reading else { throw ListingFailure.busy }
        reading = true
        revision &+= 1
        let operation = revision
        lastResult = nil
        if publishUserView { userSnapshot = nil; viewID = nil }
        defer { reading = false }
        let session: SessionContext
        do { session = try await sessions.currentSession() }
        catch { invalidate(); throw listingError(error) }
        var total: Int?
        var entries: [RecordingEntry] = []
        var covered: [ClosedRange<Int>] = []
        var failure: ListingFailure?
        do {
            guard (1...ReceiveLimits.maximumWindowCount).contains(configuration.windowSize), configuration.responseTimeout > .zero else {
                throw ListingFailure.invalidConfiguration
            }
            // Only the last count of a read keeps its whole window. Its connection then
            // stays open and observed, so a card that leaves afterwards is still noticed.
            let count = try await checkedCount(session, operation: operation, mayEndEarly: true)
            total = count
            // Two independently bound zero counts; timeout never supplies zero.
            if count == 0 { _ = try await checkedCount(session, operation: operation, expected: count, mayEndEarly: false) }
            else {
                var start = 1
                while start <= count {
                    let end = min(count, start + configuration.windowSize - 1)
                    let range = start...end
                    let request = ListingWindowRequest(binding: ListingRequest(session: session, mayEndEarly: true), range: range, previous: entries)
                    try await verify(session, operation: operation)
                    let adapter = self.adapter
                    let reply = try await listingDeadline(configuration.responseTimeout, timer: configuration.deadline) { try await adapter.window(request) }
                    try await verify(session, operation: operation)
                    guard reply.request == request else { throw ListingFailure.staleResponse }
                    guard reply.windowEnded else { throw ListingFailure.unfinishedWindow }
                    let page = try ListResponse.decodeWindow(notifications: reply.notifications, range: range, previous: entries)
                    _ = try await checkedCount(session, operation: operation, expected: count, mayEndEarly: end < count)
                    // Public indices are current-result aliases, as in P0's finish().
                    // Raw response indices are neither identity nor download targets.
                    let firstAlias = entries.count + 1
                    entries += page.enumerated().map { offset, entry in
                        RecordingEntry(index: String(firstAlias + offset), originalName: entry.originalName,
                            recordedTime: entry.recordedTime, byteCount: entry.byteCount)
                    }
                    covered.append(range)
                    start = end + 1
                }
            }
            try await verify(session, operation: operation)
        } catch { failure = listingError(error) }
        let completeness: ListCompleteness = failure == nil ? .complete : (entries.isEmpty ? .unknown : .partial)
        let result = ListingReadResult(snapshot: ListSnapshot(session: session, independentCount: total,
            entries: entries, coveredRanges: covered, completeness: completeness), failure: failure)
        if operation == revision, publishUserView {
            lastResult = result
            if result.isDownloadReady { userSnapshot = result.snapshot; viewID = UUID() }
        }
        return result
    }

    public func snapshot() async throws -> ListSnapshot {
        let result = try await refresh()
        guard result.isDownloadReady else { throw result.failure ?? ListingFailure.unverifiedIdentity }
        guard !reading, lastResult?.snapshot == result.snapshot else { throw ListingFailure.invalidated }
        return result.snapshot
    }

    public func revalidate(_ expected: ListSnapshot) async throws -> ListSnapshot {
        do {
            guard let seen = userSnapshot, let token = viewID, plausible(expected) else { throw ListingFailure.incomplete }
            let expectedMetadata = try expected.entries.map(RecordingMetadata.init)
            guard seen.session == expected.session else { throw ListingFailure.sessionChanged }
            guard Set(try seen.entries.map(RecordingMetadata.init)) == Set(expectedMetadata) else { throw ListingFailure.selectionChanged }
            let result = try await read(publishUserView: false)
            guard token == viewID else { throw ListingFailure.invalidated }
            guard result.isDownloadReady else { throw result.failure ?? ListingFailure.unverifiedIdentity }
            let current = result.snapshot
            guard current.session == expected.session else { throw ListingFailure.sessionChanged }
            guard current.independentCount == expected.independentCount,
                  Set(try current.entries.map(RecordingMetadata.init)) == Set(expectedMetadata) else { throw ListingFailure.selectionChanged }
            lastResult = result
            return current
        } catch {
            // Never leave the unconfirmed new card/catalog cached. A second prepare
            // cannot adopt it: an explicit refresh AND a new choice are required.
            if listingError(error) != .busy { invalidate() }
            throw listingError(error)
        }
    }

    public func selectionIntent(for entry: RecordingEntry, forceDownload: Bool = false) throws -> ListingSelectionIntent {
        guard entry.byteCount <= ReceiveLimits.maximumFileBytes else { throw ListingFailure.exceedsFileLimit }
        do {
            guard let seen = userSnapshot, let token = viewID, lastResult?.isDownloadReady == true, !reading else { throw ListingFailure.incomplete }
            let key = try RecordingMetadata(entry)
            guard try seen.entries.filter({ try RecordingMetadata($0) == key }).count == 1 else { throw ListingFailure.selectionChanged }
            return ListingSelectionIntent(snapshot: seen, entry: entry, forceDownload: forceDownload, viewID: token)
        } catch { throw listingError(error) }
    }

    public func candidate(for entry: RecordingEntry) async throws -> CandidateMatch {
        guard !reading else { throw ListingFailure.busy }
        guard entry.byteCount <= ReceiveLimits.maximumFileBytes else { throw ListingFailure.exceedsFileLimit }
        let operation = revision
        do {
            let resolved = try await resolveCandidate(entry)
            guard revision == resolved.operation, !reading else { throw ListingFailure.invalidated }
            return resolved.match
        } catch {
            let mapped = listingError(error)
            // A pure query cannot revoke a view for a missing selection, nor
            // invalidate a newer refresh after this query has been superseded.
            if revision == operation, !reading,
               mapped != .busy && mapped != .selectionChanged && mapped != .incomplete { invalidate() }
            throw mapped
        }
    }

    // Legacy interface remains: invocation is a new explicit choice in the currently
    // displayed view. Callers retaining a choice across awaits should use the intent.
    public func prepareSelection(_ entry: RecordingEntry, forceDownload: Bool = false) async throws -> ListingSelection {
        let intent = try selectionIntent(for: entry, forceDownload: forceDownload)
        return try await prepareSelection(intent)
    }

    public func prepareSelection(_ intent: ListingSelectionIntent) async throws -> ListingSelection {
        try await prepareSelections([intent])[0]
    }

    /// Prepares several chosen recordings with ONE new read of the whole list. Every rule
    /// of `prepareSelection(_:)` applies to each of them, and one refusal refuses them all.
    /// The result has the order of `entries`.
    public func prepareSelections(_ entries: [RecordingEntry]) async throws -> [ListingSelection] {
        guard !entries.isEmpty else { throw ListingFailure.selectionChanged }
        return try await prepareSelections(entries.map { try selectionIntent(for: $0) })
    }

    // Never empty. All intents belong to one view: they must name the current one.
    private func prepareSelections(_ intents: [ListingSelectionIntent]) async throws -> [ListingSelection] {
        let first = intents[0]
        guard intents.allSatisfy({ $0.viewID == viewID && $0.snapshot == userSnapshot }) else { throw ListingFailure.invalidated }
        do {
            _ = try await revalidate(first.snapshot)
            var selections: [ListingSelection] = []
            for intent in intents { selections.append(try await resolvedSelection(intent)) }
            return selections
        } catch {
            let mapped = listingError(error)
            if first.viewID == viewID, mapped != .ambiguousCandidate && mapped != .busy { invalidate() }
            throw mapped
        }
    }

    private func resolvedSelection(_ intent: ListingSelectionIntent) async throws -> ListingSelection {
        let resolved = try await resolveCandidate(intent.entry)
        guard revision == resolved.operation, intent.viewID == viewID, !reading else { throw ListingFailure.invalidated }
        let needsDownload: Bool
        switch resolved.match {
        case .none: needsDownload = true
        case .candidate(let copy): needsDownload = intent.forceDownload || copy.state != .verified
        case .ambiguous(let copies):
            guard intent.forceDownload || copies.allSatisfy({ $0.state != .verified }) else { throw ListingFailure.ambiguousCandidate }
            needsDownload = true
        }
        return ListingSelection(userSnapshot: intent.snapshot, session: resolved.session, forceDownload: intent.forceDownload,
            entry: resolved.entry, source: resolved.session.identity, candidate: resolved.match,
            downloadRequired: needsDownload, preserveExistingUserEdits: true, restoreDeletedUserEdits: false,
            keepSourceIndependent: true, retainNewIfCandidateUnavailable: true)
    }

    private func resolveCandidate(_ entry: RecordingEntry) async throws -> (entry: RecordingEntry, session: SessionContext, match: CandidateMatch, operation: UInt64) {
        guard !reading else { throw ListingFailure.busy }
        guard let result = lastResult, result.isDownloadReady, viewID != nil else { throw ListingFailure.incomplete }
        let operation = revision
        let session = result.snapshot.session
        try await verify(session, operation: operation)
        let key = try RecordingMetadata(entry)
        let matches = try result.snapshot.entries.filter { try RecordingMetadata($0) == key }
        guard matches.count == 1, let current = matches.first else { throw ListingFailure.selectionChanged }
        let inventory = self.inventory
        let copies: [CandidateCopy]
        do {
            copies = try await listingDeadline(configuration.responseTimeout, timer: configuration.deadline, kind: .inventory) {
                if let targeted = inventory as? any TargetedCandidateInventory {
                    // Current comes from the freshly revalidated complete list;
                    // the verified session remains checked on both sides of IO.
                    return try await targeted.copies(for: current, source: session.identity)
                }
                return try await inventory.copies()
            }
        }
        catch is CancellationError { throw ListingFailure.invalidated }
        catch ProtocolFailure.timeout { throw ListingFailure.inventoryTimeout }
        catch { throw ListingFailure.inventoryFailure }
        try await verify(session, operation: operation)
        let candidates = try copies.filter { $0.sourceIdentity == session.identity }.filter { try RecordingMetadata($0.entry) == key }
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
        let expected = count == 0 ? Set<Int>() : Set(1...count)
        return Set(snapshot.coveredRanges.flatMap(Array.init)) == expected
    }

    private func verify(_ session: SessionContext, operation: UInt64) async throws {
        guard revision == operation, !Task.isCancelled else { throw ListingFailure.invalidated }
        do { try await sessions.verify(session) } catch { throw listingError(error) }
        guard revision == operation, !Task.isCancelled else { throw ListingFailure.invalidated }
    }

    private func checkedCount(_ session: SessionContext, operation: UInt64, expected: Int? = nil, mayEndEarly: Bool) async throws -> Int {
        try await verify(session, operation: operation)
        let request = ListingRequest(session: session, mayEndEarly: mayEndEarly)
        let adapter = self.adapter
        let reply = try await listingDeadline(configuration.responseTimeout, timer: configuration.deadline) { try await adapter.independentCount(request) }
        try await verify(session, operation: operation)
        guard reply.request == request else { throw ListingFailure.staleResponse }
        guard let count = reply.count else { throw ListingFailure.unknownCount }
        guard (0...ReceiveLimits.maximumListCount).contains(count) else { throw ListingFailure.countLimit }
        if let expected, expected != count { throw ListingFailure.countChanged }
        return count
    }
}

private func listingDeadline<T: Sendable>(_ timeout: Duration, timer: any ListingDeadline,
    kind: ListingDeadlineKind = .response, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask { try await timer.wait(for: timeout, kind: kind); throw ProtocolFailure.timeout }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw ProtocolFailure.timeout }
        return result
    }
}

private func listingError(_ error: any Error) -> ListingFailure {
    if let error = error as? ListingFailure { return error }
    if let error = error as? ProtocolFailure { return .protocolFailure(error) }
    if error is CancellationError { return .invalidated }
    if error is SessionFailure { return .sessionChanged }
    return .transportFailure
}

private struct RecordingMetadata: Hashable {
    let name: String
    let normalizedTime: String
    let byteCount: UInt64
    init(_ entry: RecordingEntry) throws {
        name = entry.originalName; normalizedTime = try ListResponse.normalizedRecordingTime(entry.recordedTime); byteCount = entry.byteCount
    }
}
