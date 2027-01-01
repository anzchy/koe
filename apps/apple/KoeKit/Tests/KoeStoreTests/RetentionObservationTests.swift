import Foundation
import Testing
@testable import KoeStore

@Suite(.storeExecutor) struct RetentionObservationTests {
    private func observation(_ stage: RetentionObservationStage,
                             _ evidence: RetentionObservationEvidence) -> RetentionObservation {
        RetentionObservation(stage: stage, evidence: evidence)
    }

    @Test func savedAndReliablyPresentIsSuccessfulDownload() {
        let rows = [observation(.afterDownload, .completeComparablePresent)]
        let value = RetentionObservationMapping.assess(download: .completeCopySaved, observations: rows)
        #expect(value.outcome == .downloadSucceeded)
        #expect(value.download == .completeCopySaved)
        #expect(value.observations == rows)
    }

    @Test func savedWithoutReliableCheckRemainsSavedButUnconfirmed() {
        let rows = [observation(.afterDownload, .unconfirmed)]
        let value = RetentionObservationMapping.assess(download: .completeCopySaved, observations: rows)
        #expect(value.outcome == .downloadSucceededCardUnconfirmed)
        #expect(value.download == .completeCopySaved)
        #expect(value.observations == rows)
        #expect(RetentionObservationMapping.assess(download: .completeCopySaved, observations: []).outcome
                == .downloadSucceededCardUnconfirmed)
    }

    @Test func savedAndAbsentWithoutPriorPresentIsNotTheQ32Anomaly() {
        let rows = [observation(.afterReconnect, .completeComparableAbsent)]
        let value = RetentionObservationMapping.assess(download: .completeCopySaved, observations: rows)
        #expect(value.outcome == .downloadSucceededOriginalAbsent)
        #expect(value.download == .completeCopySaved)
        #expect(value.observations == rows)
    }

    @Test func q32RetainsBothReliableObservationsAndReportsAnomaly() {
        let rows = [observation(.afterDownload, .completeComparablePresent),
                    observation(.afterReconnect, .completeComparableAbsent)]
        let value = RetentionObservationMapping.assess(download: .completeCopySaved, observations: rows)
        #expect(value.outcome == .downloadSucceededCardAnomalous)
        #expect(value.download == .completeCopySaved)
        #expect(value.observations == rows)
        #expect(value.observations.count == 2)
    }

    @Test func laterUnconfirmedRecheckCannotEraseKnownQ32Anomaly() {
        let rows = [observation(.afterDownload, .completeComparablePresent),
                    observation(.afterReconnect, .completeComparableAbsent),
                    observation(.readOnlyRecheck, .unconfirmed)]
        let value = RetentionObservationMapping.assess(download: .completeCopySaved, observations: rows)
        #expect(value.outcome == .downloadSucceededCardAnomalous)
        #expect(value.observations == rows)
        #expect(value.download == .completeCopySaved)
    }

    @Test func unreliablePostDownloadEvidenceDoesNotInventAnomaly() {
        let rows = [observation(.afterDownload, .unconfirmed),
                    observation(.afterReconnect, .completeComparableAbsent)]
        #expect(RetentionObservationMapping.assess(download: .completeCopySaved, observations: rows).outcome
                == .downloadSucceededOriginalAbsent)
    }

    @Test func noCompleteCopyCannotBecomeSavedByAnyCardObservation() {
        let rows = [observation(.afterDownload, .completeComparablePresent),
                    observation(.afterReconnect, .completeComparableAbsent)]
        let value = RetentionObservationMapping.assess(download: .noCompleteCopy, observations: rows)
        #expect(value.outcome == .downloadFailed)
        #expect(value.download == .noCompleteCopy)
        #expect(value.observations == rows)
        #expect(RetentionObservationMapping.assess(download: .noCompleteCopy, observations: []).outcome
                == .downloadFailed)
    }

    @Test func minimalObservationContractsRoundTripWithoutWholeListing() throws {
        let rows = [observation(.afterDownload, .completeComparablePresent),
                    observation(.afterReconnect, .completeComparableAbsent),
                    observation(.readOnlyRecheck, .unconfirmed)]
        let bytes = try JSONEncoder().encode(rows)
        #expect(try JSONDecoder().decode([RetentionObservation].self, from: bytes) == rows)
        let object = try JSONSerialization.jsonObject(with: bytes)
        let fields = try #require(object as? [[String: Any]])
        #expect(fields.count == 3)
        #expect(fields.allSatisfy { Set($0.keys) == Set(["id", "stage", "evidence"]) })
        #expect(Set(rows.map(\.id)).count == rows.count)
    }
}
