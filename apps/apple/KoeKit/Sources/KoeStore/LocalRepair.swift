import Foundation
import KoeDownload

// Local-only repair for work that a storage fault or a forced quit left behind.
// This type holds a library and nothing else: no session, list, source or queue,
// so it cannot reconnect, resend or start a download. A new transfer always needs
// its own explicit authorization elsewhere.
public enum LocalRepairFormalFile: String, Codable, Equatable, Sendable {
    case verified, missing, damaged, unverified, notPublished
}
public enum LocalRepairTemporaryFile: String, Codable, Equatable, Sendable {
    case absent
    case redundantDuplicate   // separate file, same bytes as the verified original
    case redundantName        // second name of the verified formal file
    case completeUnpublished  // receipt-bound complete bytes with no verified replacement
    case unverified           // present, but does not match its receipt
    case inUse                // still owned by a live download in this process
}
public enum LocalRepairAction: String, Codable, Equatable, Sendable {
    case none, waitForActiveDownload, recheckLocally, cleanRedundantTemporary, reviewLocally
}
public struct LocalRepairItem: Codable, Equatable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID?
    public let registration: DownloadRegistrationState? // nil: stored evidence is unreadable
    public let recordingID: RecordingID?
    public let formalFile: LocalRepairFormalFile
    public let temporaryFile: LocalRepairTemporaryFile
    public let action: LocalRepairAction
}
public struct LocalRepairReport: Codable, Equatable, Sendable {
    // Only operations that need attention. Healthy registered copies are C3's
    // inventory concern and are not re-hashed here.
    public let items: [LocalRepairItem]
    // Counted, never named, adopted or removed.
    public let unattributedTemporaries: Int
    public let unattributedFiles: Int
    // A recheck ran, but a verified local file could still not be registered.
    // C2 does not expose why (storage or attribution), so no cause is guessed.
    public let registrationStillRefused: Bool
}
public enum LocalRepairRetentionReason: String, Codable, Equatable, Sendable {
    case notCommitted, evidenceUnreadable, activeDownload, formalCopyUnverified, temporaryConflict, storageUnavailable
}
public enum LocalRepairCleanupOutcome: Codable, Equatable, Sendable {
    case removed, alreadyClean, retained(LocalRepairRetentionReason)
}
public struct LocalRepairCleanupResult: Codable, Equatable, Sendable {
    public let operationID: OperationID
    public let outcome: LocalRepairCleanupOutcome
    public let directorySynced: Bool
    public let formalCopyVerifiedAfterwards: Bool
}
package enum LocalRepairBoundary: Equatable, Sendable { case beforeTemporaryUnlink, afterTemporaryUnlink }

public struct LocalRepair: Sendable {
    private let library: KoeLibrary
    private let observer: (@Sendable (LocalRepairBoundary) -> Void)?
    public init(library: KoeLibrary) { self.init(library: library, observer: nil) }
    package init(library: KoeLibrary, observer: (@Sendable (LocalRepairBoundary) -> Void)?) { self.library = library; self.observer = observer }

    // Reads only: no database write, no rename, no removal.
    public func inspect() async throws -> LocalRepairReport {
        try await library.withValidatedDatabase { try $0.localRepairReport(registrationStillRefused: false) }
    }
    // Explicit local recheck after space, permission or location was restored.
    // Registration stays C2's existing idempotent reconciliation; an unpublished
    // file is never published and nothing is removed here.
    public func recheck() async throws -> LocalRepairReport {
        try await library.withValidatedDatabase { try $0.localRepairRecheck() }
    }
    public func cleanRedundantTemporary(_ operation: OperationID) async throws -> LocalRepairCleanupResult {
        try await library.withValidatedDatabase { [observer] in try $0.cleanRedundantTemporary(operation, observer: observer) }
    }
}
