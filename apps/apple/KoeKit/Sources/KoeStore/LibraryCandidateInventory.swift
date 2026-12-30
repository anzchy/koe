import Foundation
import KoeProtocol
import KoeSession

extension KoeLibrary {
    // Index/attribution only: no content scan and no invented validation result.
    public func candidateSnapshot(for target: LibraryCandidateTarget) async throws -> LibraryCandidateSnapshot {
        do {
            try Task.checkCancellation()
            let values = try withValidatedDatabase { database in
                try database.candidateRows(serial: target.verifiedSerial, name: target.originalName,
                    times: (target.normalizedRecordedTime, target.formattedRecordedTime), bytes: target.byteCount,
                    cooperateWithCancellation: true)
            }
            try Task.checkCancellation()
            return LibraryCandidateSnapshot(target: target, candidates: values)
        } catch {
            // withValidatedDatabase retains Store's controlled error mapping;
            // cancellation remains cancellation for the inventory deadline owner.
            try Task.checkCancellation()
            throw error
        }
    }
}

public struct LibraryCandidateInventory: TargetedCandidateInventory {
    private let library: KoeLibrary
    public init(library: KoeLibrary) { self.library = library }

    public func copies() async throws -> [CandidateCopy] {
        try Task.checkCancellation()
        throw LibraryCandidateIssue.targetRequired
    }

    public func copies(for entry: RecordingEntry, source: IdentityEvidence) async throws -> [CandidateCopy] {
        try Task.checkCancellation()
        let target = try LibraryCandidateTarget(source: source, entry: entry)
        let snapshot = try await library.candidateSnapshot(for: target)
        try Task.checkCancellation()
        // Phase1 has durable attribution, not a validated health cache. Never
        // suppress these rows into .none or label them verified/damaged. Selected
        // strict revalidation and effective-copy projection follow the real RED.
        guard snapshot.candidates.isEmpty else { throw LibraryCandidateIssue.needsRevalidation }
        return []
    }
}
