import Foundation
import KoeProtocol
import KoeSession

// Controlled errors only. These values never include a path, title, source ID
// string, underlying SQLite/OS error, or a capability to publish/delete a file.
public enum LibraryCandidateIssue: String, Error, Equatable, Sendable {
    case targetRequired, unverifiedSource, invalidTarget, needsRevalidation
}

// A lookup key, NOT a logical/source/copy ID. Existing typed IDs come exclusively
// from the rows returned by Store. Reordering a list cannot change this key.
public struct LibraryCandidateTarget: Equatable, Sendable {
    public let verifiedSerial: String
    public let originalName: String
    public let normalizedRecordedTime: String
    public let byteCount: UInt64
    let formattedRecordedTime: String

    public init(source: IdentityEvidence, entry: RecordingEntry) throws {
        guard case .verifiedSerial(let serial) = source, !serial.isEmpty else {
            throw LibraryCandidateIssue.unverifiedSource
        }
        do {
            guard (1...128).contains(entry.originalName.utf8.count),
                  entry.byteCount > 0, entry.byteCount <= ReceiveLimits.maximumFileBytes else {
                throw LibraryCandidateIssue.invalidTarget
            }
            let normalized = try ListResponse.normalizedRecordingTime(entry.recordedTime)
            // Consume the existing strict list parser instead of copying its name
            // validator. The synthetic index is a parser alias, never an identity.
            let body = Data("1,\(entry.originalName),\(normalized),\(entry.byteCount);".utf8)
            let wire = try Frame(command: 0x0043, body: body).encoded()
            let parsed = try ListResponse.decode(notifications: [wire], independentCount: 1)
            guard parsed.count == 1, parsed[0].originalName == entry.originalName,
                  parsed[0].byteCount == entry.byteCount else { throw LibraryCandidateIssue.invalidTarget }
            let digits = Array(normalized.utf8)
            func part(_ range: Range<Int>) -> String { String(decoding: digits[range], as: UTF8.self) }
            verifiedSerial = serial
            originalName = entry.originalName
            normalizedRecordedTime = normalized
            formattedRecordedTime = "\(part(0..<4))-\(part(4..<6))-\(part(6..<8)) \(part(8..<10)):\(part(10..<12)):\(part(12..<14))"
            byteCount = entry.byteCount
        } catch { throw LibraryCandidateIssue.invalidTarget }
    }
}

public struct LibraryCandidateSnapshot: Equatable, Sendable {
    public let target: LibraryCandidateTarget
    public let candidates: [LibraryCandidate]
    // A pending C2 outcome has attribution but may not yet have a recording/copy
    // row. Keep that fact separate; never invent a candidate ID or mark missing.
    public let hasUnsettledDownload: Bool
    public init(target: LibraryCandidateTarget, candidates: [LibraryCandidate], hasUnsettledDownload: Bool = false) {
        self.target = target; self.candidates = candidates; self.hasUnsettledDownload = hasUnsettledDownload
    }
    public var requiresLocalRevalidation: Bool {
        hasUnsettledDownload || candidates.contains { $0.health == .needsRevalidation || $0.health == .pendingReview }
    }
}

// Fresh selected-target observation; raw candidateSnapshot remains attribution
// only. Revalidation never grants card/session/force-download authority and is
// not a persisted authorization or health cache.
public protocol LibraryCandidateRevalidating: Sendable {
    func revalidateCandidates(matching target: LibraryCandidateTarget) async throws -> LibraryCandidateSnapshot
}
