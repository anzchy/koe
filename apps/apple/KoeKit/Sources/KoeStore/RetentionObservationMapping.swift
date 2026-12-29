import Foundation

public enum RetentionObservationMapping {
    public static func assess(download: RetentionDownloadFact,
                              observations: [RetentionObservation]) -> RetentionAssessment {
        let outcome: RetentionVisibleOutcome
        if download == .noCompleteCopy {
            outcome = .downloadFailed
        } else {
            var presentAfterDownload = false
            var provenAnomaly = false
            for observation in observations {
                if observation.stage == .afterDownload,
                   observation.evidence == .completeComparablePresent {
                    presentAfterDownload = true
                }
                if observation.stage == .afterReconnect,
                   observation.evidence == .completeComparableAbsent,
                   presentAfterDownload {
                    provenAnomaly = true
                }
            }
            // Q32 keeps its two reliable staged observations. A later unknown
            // check cannot retract that fact or invalidate the saved local copy.
            if provenAnomaly {
                outcome = .downloadSucceededCardAnomalous
            } else {
                switch observations.last?.evidence {
                case .completeComparablePresent:
                    outcome = .downloadSucceeded
                case .completeComparableAbsent:
                    outcome = .downloadSucceededOriginalAbsent
                case .unconfirmed, nil:
                    outcome = .downloadSucceededCardUnconfirmed
                }
            }
        }
        return RetentionAssessment(download: download, observations: observations, outcome: outcome)
    }
}
