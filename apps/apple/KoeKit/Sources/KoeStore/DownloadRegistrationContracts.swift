import Foundation

// Persistent-domain declarations, not file-validation capabilities. The real
// handoff must derive/recheck these against the active selection, actual staged
// file and existing managed root. No DTO grants device I/O or permission to
// publish an unpublished file. The transport callback signature remains unfrozen
// until the synchronous/asynchronous critical-section experiment is executed.
public enum DownloadRegistrationMode: String, Codable, Equatable, Sendable {
    case ordinary, manualRetry, forcedDownload
}
public struct DownloadSelectionAttribution: Codable, Equatable, Sendable {
    public let sessionGeneration: UUID
    public let selectionID: UUID
    public let independentCount: UInt32
    public let observedCount: UInt32
    public let matchingTargets: UInt32
    public init(sessionGeneration: UUID, selectionID: UUID, independentCount: UInt32, observedCount: UInt32, matchingTargets: UInt32) {
        self.sessionGeneration = sessionGeneration; self.selectionID = selectionID
        self.independentCount = independentCount; self.observedCount = observedCount; self.matchingTargets = matchingTargets
    }
}
public struct DownloadRegistrationIntent: Codable, Equatable, Sendable {
    public let libraryID: LibraryID
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let batchID: BatchID
    public let itemID: ItemID
    public let recordingID: RecordingID
    public let source: RecordingSource
    public let selection: DownloadSelectionAttribution
    public let mode: DownloadRegistrationMode
    public let title: String?
    public init(libraryID: LibraryID, operationID: OperationID, attemptID: AttemptID,
                batchID: BatchID, itemID: ItemID, recordingID: RecordingID, source: RecordingSource,
                selection: DownloadSelectionAttribution, mode: DownloadRegistrationMode, title: String? = nil) {
        self.libraryID = libraryID; self.operationID = operationID; self.attemptID = attemptID
        self.batchID = batchID; self.itemID = itemID; self.recordingID = recordingID
        self.source = source; self.selection = selection; self.mode = mode; self.title = title
    }
}
public struct DownloadFileObjectIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public init(device: UInt64, inode: UInt64) { self.device = device; self.inode = inode }
}
public enum DownloadConfirmedUnusableCopy: String, Codable, Equatable, Sendable { case missing, damaged }
public enum DownloadPublicationDisposition: Codable, Equatable, Sendable {
    case publishNew
    case preserveDifferentContent
    case reuseVerifiedOriginal(recordingID: RecordingID, copy: LibraryCopy)
    case replaceConfirmedUnusable(recordingID: RecordingID, previousCopyID: CopyID, reason: DownloadConfirmedUnusableCopy)
}
public struct DownloadPublicationReceipt: Codable, Equatable, Sendable {
    public let intent: DownloadRegistrationIntent
    public let part: ManagedRelativePath
    // Validated new bytes at the exact planned target, even when disposition
    // retains a different, already verified original instead of publishing here.
    public let proposedCopy: LibraryCopy
    public let partObject: DownloadFileObjectIdentity
    public let disposition: DownloadPublicationDisposition
    public init(intent: DownloadRegistrationIntent, part: ManagedRelativePath, proposedCopy: LibraryCopy,
                partObject: DownloadFileObjectIdentity, disposition: DownloadPublicationDisposition) {
        self.intent = intent; self.part = part; self.proposedCopy = proposedCopy
        self.partObject = partObject; self.disposition = disposition
    }
}
public enum DownloadRegistrationState: String, Codable, Equatable, Sendable {
    case intended, receiptDurable, savedPendingRegistration, registered, pendingReview
}
public struct DownloadRegistrationResolution: Codable, Equatable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let state: DownloadRegistrationState
    public let registered: RegisteredRecording?
    public let recovered: Bool
    public init(operationID: OperationID, attemptID: AttemptID, state: DownloadRegistrationState,
                registered: RegisteredRecording? = nil, recovered: Bool = false) {
        self.operationID = operationID; self.attemptID = attemptID; self.state = state
        self.registered = registered; self.recovered = recovered
    }
}
