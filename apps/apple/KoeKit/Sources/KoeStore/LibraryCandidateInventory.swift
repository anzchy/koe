import Foundation
import KoeProtocol
import KoeSession

extension KoeLibrary: LibraryCandidateRevalidating {
    // Index/attribution only: no content scan and no invented validation result.
    public func candidateSnapshot(for target: LibraryCandidateTarget) async throws -> LibraryCandidateSnapshot {
        do {
            try Task.checkCancellation()
            let snapshot = try withValidatedDatabase { database in
                let values = try database.candidateRows(serial: target.verifiedSerial, name: target.originalName,
                    times: (target.normalizedRecordedTime, target.formattedRecordedTime), bytes: target.byteCount,
                    cooperateWithCancellation: true)
                let pending = try database.candidateTargetRequiresReview(serial: target.verifiedSerial, name: target.originalName,
                    normalizedTime: target.normalizedRecordedTime, bytes: target.byteCount)
                return LibraryCandidateSnapshot(target: target, candidates: values, hasUnsettledDownload: pending)
            }
            try Task.checkCancellation()
            return snapshot
        } catch {
            // withValidatedDatabase retains Store's controlled error mapping;
            // cancellation remains cancellation for the inventory deadline owner.
            try Task.checkCancellation()
            throw error
        }
    }

    // Fresh, selected-target observation only. No persisted health cache or
    // stat-only authorization: C2 still validates again before its own commit.
    public func revalidateCandidates(matching target: LibraryCandidateTarget) async throws -> LibraryCandidateSnapshot {
        try await revalidateCandidates(matching: target, retrying: nil)
    }
    func revalidateCandidates(matching target: LibraryCandidateTarget, retrying scope: TaskJournalRetryScope?) async throws -> LibraryCandidateSnapshot {
        let libraryID = root.libraryID
        do {
            try Task.checkCancellation()
            let snapshot = try withValidatedDatabase { database in
                let rows = try database.candidateRows(serial: target.verifiedSerial, name: target.originalName,
                    times: (target.normalizedRecordedTime, target.formattedRecordedTime), bytes: target.byteCount,
                    cooperateWithCancellation: true)
                let reviewed = try scope.map { try database.taskJournalRetainedAttempts($0, target: target, library: libraryID) } ?? []
                let pendingOutcome = try database.candidateTargetRequiresReview(serial: target.verifiedSerial, name: target.originalName,
                    normalizedTime: target.normalizedRecordedTime, bytes: target.byteCount, excluding: reviewed)
                if pendingOutcome { return LibraryCandidateSnapshot(target: target, candidates: rows, hasUnsettledDownload: true) }
                var observed: [LibraryCandidate] = []
                var witnesses: [CopyID: LibraryInspectedFile] = [:]
                var predecessors: [CopyID: [CopyID]] = [:]
                for row in rows {
                    try Task.checkCancellation()
                    let health: CopyHealth
                    do {
                        switch try database.inspectReusableDownloadCopy(row.copy, cooperateWithCancellation: true) {
                        case .verified(let file): health = .verified; witnesses[row.copy.id] = file
                        case .missing: health = .missing
                        case .damaged: health = .damaged
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch { health = .needsRevalidation } // no evidence for missing/damaged
                    observed.append(observedCandidate(row, health: health))
                    predecessors[row.copy.id] = try database.candidateReplacementPredecessors(row)
                }
                // All selected witnesses must still name the same objects after
                // the other selected copies and C2 provenance have been read.
                for index in observed.indices {
                    try Task.checkCancellation()
                    if let file = witnesses[observed[index].copy.id] {
                        do { try file.validate() }
                        catch { observed[index] = observedCandidate(observed[index], health: .needsRevalidation) }
                    }
                }
                try database.validate()
                var superseded = Set<CopyID>()
                var byID: [CopyID: LibraryCandidate] = [:]
                for row in observed {
                    guard byID.updateValue(row, forKey: row.copy.id) == nil else { throw StoreIssue.operationConflict }
                }
                for current in observed where current.health == .verified {
                    var pending = predecessors[current.copy.id] ?? [], visited = Set([current.copy.id])
                    while let id = pending.popLast() {
                        try Task.checkCancellation()
                        guard visited.insert(id).inserted, let old = byID[id],
                              old.recordingID == current.recordingID,
                              old.copy.byteCount == current.copy.byteCount, old.copy.sha256 == current.copy.sha256,
                              old.health == .missing || old.health == .damaged else { continue }
                        // Only a committed replacement chain ending in a fresh
                        // valid copy can retire confirmed bad history. Unknown
                        // and other logical recordings never disappear here.
                        superseded.insert(id)
                        pending.append(contentsOf: predecessors[id] ?? [])
                    }
                }
                try Task.checkCancellation()
                return LibraryCandidateSnapshot(target: target, candidates: observed.filter { !superseded.contains($0.copy.id) })
            }
            try Task.checkCancellation()
            return snapshot
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

}

public struct LibraryCandidateInventory: TargetedCandidateInventory {
    private let library: KoeLibrary
    private let retryScope: TaskJournalRetryScope?
    public init(library: KoeLibrary) { self.library = library; retryScope = nil }
    // Only for a user-requested retry of one journal item. Everything else
    // unsettled for the target, and every other target, still blocks.
    public init(library: KoeLibrary, retrying scope: TaskJournalRetryScope) { self.library = library; retryScope = scope }

    public func copies() async throws -> [CandidateCopy] {
        try Task.checkCancellation()
        throw LibraryCandidateIssue.targetRequired
    }

    public func copies(for entry: RecordingEntry, source: IdentityEvidence) async throws -> [CandidateCopy] {
        try Task.checkCancellation()
        let target = try LibraryCandidateTarget(source: source, entry: entry)
        let snapshot = try await library.revalidateCandidates(matching: target, retrying: retryScope)
        try Task.checkCancellation()
        guard !snapshot.requiresLocalRevalidation else { throw LibraryCandidateIssue.needsRevalidation }
        let root = await library.root
        try Task.checkCancellation()
        return try snapshot.candidates.map { candidate in
            try Task.checkCancellation()
            let state: CandidateState
            switch candidate.health {
            case .verified: state = .verified
            case .missing: state = .missing
            case .damaged: state = .damaged
            case .needsRevalidation, .pendingReview: throw LibraryCandidateIssue.needsRevalidation
            }
            return CandidateCopy(sourceIdentity: source,
                location: root.location.appendingPathComponent(candidate.copy.relativePath.value),
                entry: entry, state: state, contentDigest: candidate.copy.sha256)
        }
    }
}

private func observedCandidate(_ row: LibraryCandidate, health: CopyHealth) -> LibraryCandidate {
    LibraryCandidate(recordingID: row.recordingID, source: row.source, copy: row.copy, health: health)
}
