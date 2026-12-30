import Foundation
import KoeDownload

// What a person can do about a library-level refusal. Rebuilding, emptying or
// silently recreating a library is deliberately not an option here.
public enum LibraryRepairGuidance: String, Codable, Equatable, Sendable {
    case restoreLibraryLocation, restoreAccessOrSpace, closeOtherWriter, useNewerApp, reviewLocally, none
}
public struct LibraryFault: Codable, Equatable, Sendable {
    public let issue: StoreIssue
    public init(issue: StoreIssue) { self.issue = issue }
    public var guidance: LibraryRepairGuidance {
        switch issue {
        case .rootMissing, .rootIdentityMismatch, .linkedObject: return .restoreLibraryLocation
        case .storageUnavailable: return .restoreAccessOrSpace
        case .writerBusy: return .closeOtherWriter
        case .unsupportedVersion: return .useNewerApp
        case .unsafeRelativePath, .invalidCompleteFile, .operationConflict: return .reviewLocally
        case .implementationPending, .invalidRequest, .closed, .notFound: return .none
        }
    }
}
extension StoreIssue: DownloadStorageFaultClassifying {
    public var storageFaultCause: DownloadStorageFaultCause? {
        switch self {
        case .rootMissing, .rootIdentityMismatch, .linkedObject: return .locationUnavailable
        case .storageUnavailable, .invalidCompleteFile, .writerBusy: return .unclassified
        case .implementationPending, .invalidRequest, .unsafeRelativePath, .operationConflict, .closed, .notFound, .unsupportedVersion: return nil
        }
    }
}
