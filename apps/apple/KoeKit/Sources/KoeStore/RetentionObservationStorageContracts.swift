import Foundation

// Settled physical result for one download attempt, not a replacement for the
// C2 publication/registration state machine. Saved may precede registration.
public struct RetentionDownloadRecord: Equatable, Codable, Sendable {
    public let attemptID: AttemptID
    public let download: RetentionDownloadFact
    public let recordingID: RecordingID?
    public let copyID: CopyID?
    public init(attemptID: AttemptID, download: RetentionDownloadFact,
                recordingID: RecordingID? = nil, copyID: CopyID? = nil) {
        self.attemptID = attemptID; self.download = download
        self.recordingID = recordingID; self.copyID = copyID
    }
}

public struct RetentionHistory: Equatable, Codable, Sendable {
    public let record: RetentionDownloadRecord
    public let observations: [RetentionObservation]
    public init(record: RetentionDownloadRecord, observations: [RetentionObservation]) {
        self.record = record; self.observations = observations
    }
    public var assessment: RetentionAssessment {
        RetentionObservationMapping.assess(download: record.download, observations: observations)
    }
}
