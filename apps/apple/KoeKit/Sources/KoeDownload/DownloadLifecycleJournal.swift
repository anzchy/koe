import Foundation

// Observed lifecycle only. C2's operation/registration facts remain the sole
// publication authority; a cancellation observation cannot erase a saved copy.
public enum DownloadLifecyclePhase: String, CaseIterable, Equatable, Sendable {
    case waiting, connecting, receiving, awaitingCompletion, awaitingWindowEnd
    case validating, publishing, commitUnknown, cancelRequested, settled, interrupted
}

public enum DownloadLifecycleIssue: String, Error, Equatable, Sendable {
    case invalidCheckpoint, inconsistentRegistration
}

// Deliberately not a Codable DownloadRequest or a resumable capability. No live
// session, credential, response stream, force grant or clock origin crosses here.
// Store maps runtime item IDs to its stable ItemID explicitly; UUID equality
// across different domains is not an identity-mapping policy.
public struct DownloadLifecycleCheckpoint: Equatable, Sendable {
    public let itemID: UUID
    public let attemptID: UUID
    public let processEpoch: UUID
    public let sequence: UInt64
    public let phase: DownloadLifecyclePhase
    public let effectiveBytes: UInt64
    public let targetBytes: UInt64
    public let operationID: UUID?
    public let registration: ManagedRegistrationAcknowledgement?
    public let issue: DownloadIssue?

    public init(itemID: UUID, attemptID: UUID, processEpoch: UUID, sequence: UInt64,
                phase: DownloadLifecyclePhase, effectiveBytes: UInt64, targetBytes: UInt64,
                operationID: UUID? = nil,
                registration: ManagedRegistrationAcknowledgement? = nil,
                issue: DownloadIssue? = nil) throws {
        guard sequence > 0, sequence <= UInt64(Int64.max),
              targetBytes > 0, targetBytes <= 128 * 1024 * 1024,
              effectiveBytes <= targetBytes else { throw DownloadLifecycleIssue.invalidCheckpoint }
        if let registration {
            guard registration.attemptID == attemptID,
                  operationID == nil || operationID == registration.operationID else {
                throw DownloadLifecycleIssue.inconsistentRegistration
            }
        }
        self.itemID = itemID; self.attemptID = attemptID; self.processEpoch = processEpoch
        self.sequence = sequence; self.phase = phase
        self.effectiveBytes = effectiveBytes; self.targetBytes = targetBytes
        self.operationID = operationID ?? registration?.operationID
        self.registration = registration; self.issue = issue
    }
}

public protocol DownloadLifecycleJournal: Sendable {
    // Return only after the checkpoint is durably recorded, or throw. A caller
    // must revalidate attempt/control ownership after awaiting this operation.
    // This is not a publication permit, a retry grant or an acceptance verdict.
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws
}
