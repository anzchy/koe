import Foundation

public enum RetentionObservationDomain: StoreIDDomain {}
public typealias RetentionObservationID = StoreID<RetentionObservationDomain>

// This describes only the physical result. Registration and card retention are
// separate facts; a saved complete copy is not changed by a later card check.
public enum RetentionDownloadFact: String, Equatable, Codable, Sendable {
    case completeCopySaved, noCompleteCopy
}

public enum RetentionObservationStage: String, Equatable, Codable, Sendable {
    case afterDownload, afterReconnect, readOnlyRecheck
}

// Presence/absence asserts a complete comparable target check by the caller.
// Unknown carries no inference about deletion or which application acted.
// No full listing, source metadata, credentials or Probe types are retained.
public enum RetentionObservationEvidence: String, Equatable, Codable, Sendable {
    case completeComparablePresent, completeComparableAbsent, unconfirmed
}

public struct RetentionObservation: Equatable, Codable, Sendable {
    public let id: RetentionObservationID
    public let stage: RetentionObservationStage
    public let evidence: RetentionObservationEvidence
    public init(id: RetentionObservationID = RetentionObservationID(),
                stage: RetentionObservationStage, evidence: RetentionObservationEvidence) {
        self.id = id; self.stage = stage; self.evidence = evidence
    }
}

// The ADR0002 five visible outcomes, without UI strings or platform dependencies.
public enum RetentionVisibleOutcome: String, Equatable, Codable, Sendable {
    case downloadSucceeded
    case downloadSucceededCardUnconfirmed
    case downloadSucceededCardAnomalous
    case downloadSucceededOriginalAbsent
    case downloadFailed
}

public struct RetentionAssessment: Equatable, Codable, Sendable {
    public let download: RetentionDownloadFact
    public let observations: [RetentionObservation]
    public let outcome: RetentionVisibleOutcome
    public init(download: RetentionDownloadFact, observations: [RetentionObservation],
                outcome: RetentionVisibleOutcome) {
        self.download = download; self.observations = observations; self.outcome = outcome
    }
}
