import Foundation

// RED-phase storage facade only. These operations intentionally fail closed
// until C2's real SQLite migration and download publication seam are integrated.
// No in-memory pseudoDB, post-saved retroactive receipt, implicit registration,
// publication, cleanup, or card request is provided by this scaffold.
// Async library access does NOT choose the transport-side callback signature.
public struct DownloadRegistrationHandoff: Sendable {
    private let library: KoeLibrary
    public init(library: KoeLibrary) { self.library = library }

    public func persistIntent(_ intent: DownloadRegistrationIntent) async throws {
        let layout = try await library.validateManagedRoot()
        guard intent.libraryID == layout.root.libraryID else { throw StoreIssue.rootIdentityMismatch }
        throw StoreIssue.implementationPending
    }
    public func persistValidatedReceipt(_ receipt: DownloadPublicationReceipt) async throws {
        let layout = try await library.validateManagedRoot()
        guard receipt.intent.libraryID == layout.root.libraryID else { throw StoreIssue.rootIdentityMismatch }
        throw StoreIssue.implementationPending
    }
    public func resolution(for operation: OperationID) async throws -> DownloadRegistrationResolution? {
        _ = try await library.validateManagedRoot()
        throw StoreIssue.implementationPending
    }
    public func reconcile() async throws -> [DownloadRegistrationResolution] {
        _ = try await library.validateManagedRoot()
        throw StoreIssue.implementationPending
    }
}
