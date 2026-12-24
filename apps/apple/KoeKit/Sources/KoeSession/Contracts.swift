import Foundation
import KoeProtocol

public enum IdentityEvidence: Equatable, Sendable {
    case verifiedSerial(String)
    // Synthetic 0.1.8 regression only; never equivalent to verifiedSerial.
    case weakAdvertisement(manufacturerPrefix: Data, name: String)
}

public struct FirmwareEvidence: Equatable, Sendable {
    public let advertisementVersion: String
    public let deviceInformationVersion: String
    public init(advertisementVersion: String, deviceInformationVersion: String) {
        self.advertisementVersion = advertisementVersion; self.deviceInformationVersion = deviceInformationVersion
    }
}

public struct SessionContext: Equatable, Sendable {
    public let generation: UUID
    public let identity: IdentityEvidence
    public let firmware: FirmwareEvidence
    public init(generation: UUID, identity: IdentityEvidence, firmware: FirmwareEvidence) {
        self.generation = generation; self.identity = identity; self.firmware = firmware
    }
}

public enum SessionFailure: Error, Equatable, Sendable { case unavailable, staleSession, identityChanged, incompleteSnapshot, listChanged }

// 02 implements connection/authentication later. A consumer never needs a CBPeripheral.
public protocol SessionProviding: Sendable {
    func currentSession() async throws -> SessionContext
    func verify(_ expected: SessionContext) async throws
}

public enum ListCompleteness: Equatable, Sendable { case complete, partial, unknown }

public struct ListSnapshot: Equatable, Sendable {
    public let session: SessionContext
    public let independentCount: Int?
    public let entries: [RecordingEntry]
    public let coveredRanges: [ClosedRange<Int>]
    public let completeness: ListCompleteness
    public init(session: SessionContext, independentCount: Int?, entries: [RecordingEntry],
                coveredRanges: [ClosedRange<Int>], completeness: ListCompleteness) {
        self.session = session; self.independentCount = independentCount; self.entries = entries
        self.coveredRanges = coveredRanges; self.completeness = completeness
    }
}

public enum CandidateState: Equatable, Sendable { case verified, missing, damaged }

public struct CandidateCopy: Equatable, Sendable {
    public let sourceIdentity: IdentityEvidence
    public let location: URL
    public let entry: RecordingEntry
    public let state: CandidateState
    public let contentDigest: String?
    public init(sourceIdentity: IdentityEvidence, location: URL, entry: RecordingEntry, state: CandidateState, contentDigest: String?) {
        self.sourceIdentity = sourceIdentity
        self.location = location; self.entry = entry; self.state = state; self.contentDigest = contentDigest
    }
}

public enum CandidateMatch: Equatable, Sendable {
    case none, candidate(CandidateCopy), ambiguous([CandidateCopy])
}

// 03 owns list revalidation and pre-download candidate matching, not file cleanup.
public protocol ListProviding: Sendable {
    func snapshot() async throws -> ListSnapshot
    func revalidate(_ expected: ListSnapshot) async throws -> ListSnapshot
    func candidate(for entry: RecordingEntry) async throws -> CandidateMatch
}
