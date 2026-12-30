import Foundation
import KoeDownload
import KoeProtocol

// Optimistic row fingerprint only, NOT proof of quiescence or authorization.
struct TaskJournalColdReference: Sendable {
    let batch: BatchID
    let item: ItemID
    let source: TaskJournalSource
    let attempt: AttemptID
    let epoch: UUID
    let sequence: UInt64
    let operation: OperationID?
}
public struct TaskJournalColdCommit: Sendable {
    public let item: ItemID
    public let previous: AttemptID
    public let attempt: AttemptID
    public let connectingSequence: UInt64
}

extension LibraryDatabase {
    func taskJournalColdReference(_ batch: BatchID, item: TaskJournalItemSeed, replacing: AttemptID,
                                  library: LibraryID) throws -> TaskJournalColdReference {
        guard let history = try taskJournalHistory(batch, library: library),
              let stored = history.items.first(where: { $0.id == item.id }), stored.source == item.source,
              stored.currentAttemptID == replacing, let old = stored.attempts.last, old.id == replacing, old.recordingID == nil,
              let last = old.checkpoints.last else { throw StoreIssue.operationConflict }
        return .init(batch: batch, item: item.id, source: item.source, attempt: replacing,
                     epoch: old.processEpoch, sequence: last.sequence, operation: old.operationID)
    }
    func taskJournalValidateCold(_ expected: TaskJournalColdReference, item: TaskJournalItemSeed,
                                 newRuntime: UUID, library: LibraryID) throws {
        let current = try taskJournalColdReference(expected.batch, item: item, replacing: expected.attempt, library: library)
        guard current.epoch == expected.epoch, current.sequence == expected.sequence,
              current.operation == expected.operation, current.source == expected.source else { throw StoreIssue.operationConflict }
        // B opens its own canonical reads. Never call it inside validatedWrite.
        switch try downloadAttemptReview(expected.attempt) {
        case .unknown, .registered: throw StoreIssue.operationConflict
        case .noBoundOperation(let attempt):
            guard attempt == expected.attempt, expected.operation == nil else { throw StoreIssue.operationConflict }
        case .bound(let intent, let review):
            guard intent.libraryID == library, intent.batchID == expected.batch, intent.attemptID == expected.attempt,
                  intent.itemID.rawValue != newRuntime,
                  expected.operation == nil || expected.operation == intent.operationID,
                  intent.source.verifiedSerial == item.source.verifiedSerial,
                  intent.source.originalName == item.source.originalName,
                  intent.source.byteCount == item.source.byteCount,
                  try ListResponse.normalizedRecordingTime(intent.source.recordedTime) == item.source.recordedTime,
                  let resolution = review.resolution, resolution.operationID == intent.operationID,
                  resolution.attemptID == expected.attempt,
                  resolution.state != .registered, resolution.state != .savedPendingRegistration else { throw StoreIssue.operationConflict }
            // C2's runtime ItemID is provenance, never C4's stable ItemID.
            guard review.receiptObservation == .noReceiptForBoundIntent || review.retainedUnpublished != nil else {
                throw StoreIssue.operationConflict
            }
        }
    }
}
