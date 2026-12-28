import Foundation

public enum RetentionObservationMapping {
    // Explicit RED scaffold. Persistence is not implemented and this baseline
    // intentionally does not yet derive ADR0002's saved-copy outcomes.
    public static func assess(download: RetentionDownloadFact,
                              observations: [RetentionObservation]) -> RetentionAssessment {
        RetentionAssessment(download: download, observations: observations, outcome: .downloadFailed)
    }
}
