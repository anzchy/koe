import Foundation

// RED-stage fail-closed backend. GRDB/version/schema/locking await the independent
// dependency probe. This creates no placeholder DB/root, owns no fake lock, and
// never claims that volatile memory is a durable registration.
public actor KoeLibrary {
    public let root: ManagedLibraryRoot
    private var closed = false
    private init(root: ManagedLibraryRoot) { self.root = root }
    public static func open(_ intent: LibraryOpenIntent) async throws -> KoeLibrary {
        throw StoreIssue.implementationPending
    }
    public func registerCompleteCopy(_ request: CompleteCopyRegistration) async throws -> RegisteredRecording {
        guard !closed else { throw StoreIssue.closed }
        throw StoreIssue.implementationPending
    }
    public func recording(_ id: RecordingID) async throws -> RegisteredRecording? {
        guard !closed else { throw StoreIssue.closed }
        throw StoreIssue.implementationPending
    }
    public func registration(for operation: OperationID) async throws -> RegisteredRecording? {
        guard !closed else { throw StoreIssue.closed }
        throw StoreIssue.implementationPending
    }
    public func candidates(matching source: RecordingSource) async throws -> [LibraryCandidate] {
        guard !closed else { throw StoreIssue.closed }
        throw StoreIssue.implementationPending
    }
    public func registerMigrations(_ migrations: [LibraryMigrationRegistration]) async throws {
        guard !closed else { throw StoreIssue.closed }
        throw StoreIssue.implementationPending
    }
    public func close() async { closed = true }
}
