import Foundation

// Internal synchronous observation only. Nil by default; no scheduling or
// semantic change without a test explicitly installing a synthetic callback.
enum LibraryRegistrationObservation: Equatable, Sendable {
    case transactionBeforeFinalValidation, transactionAfterFinalValidation, committedBeforeFileRevalidation
}

// One actor and one OS writer lease own one real GRDB/SQLite queue. The module
// exports domain values only, never a database connection or filesystem FD.
public actor KoeLibrary {
    public let root: ManagedLibraryRoot
    private var database: LibraryDatabase?
    private var lease: LibraryRootLease?
    private var registrationObserver: (@Sendable (LibraryRegistrationObservation) -> Void)?
    func observeRegistrationForTesting(_ observer: @escaping @Sendable (LibraryRegistrationObservation) -> Void) {
        registrationObserver = observer
    }
    private init(root: ManagedLibraryRoot, database: LibraryDatabase, lease: LibraryRootLease) {
        self.root = root; self.database = database; self.lease = lease
    }
    deinit { database?.close(); lease?.release() }
    public static func open(_ intent: LibraryOpenIntent) async throws -> KoeLibrary {
        try await open(intent, identityTesting: nil)
    }
    static func open(_ intent: LibraryOpenIntent, identityTesting: LibraryIdentityTestHooks?) async throws -> KoeLibrary {
        do {
            let (lease, create) = try LibraryRootLease.acquire(intent, identityTesting: identityTesting)
            do {
                let database = try LibraryDatabase(root: lease, create: create)
                do {
                    if create { try lease.publishIdentity() }
                    else { try lease.upgradeLegacyIdentityAfterValidatedDatabase() }
                    try lease.validate()
                    return KoeLibrary(root: lease.reference, database: database, lease: lease)
                } catch { database.close(); throw error }
            } catch { lease.release(); throw error }
        } catch { throw Self.issue(error) }
    }
    public func registerCompleteCopy(_ request: CompleteCopyRegistration) async throws -> RegisteredRecording {
        do {
            let (database, lease) = try resources()
            try Self.validateSource(request.source)
            guard request.copy.byteCount == request.source.byteCount,
                  request.copy.sha256.utf8.count == 64,
                  request.copy.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw StoreIssue.invalidCompleteFile }
            let inspected = try lease.inspect(request.copy)
            // Retains the inspected FD through transaction commit. Actual bytes,
            // not caller flags, establish registration's complete-file evidence.
            let result = try database.register(request, inspected: inspected, observation: registrationObserver)
            registrationObserver?(.committedBeforeFileRevalidation)
            // The transaction performed its final file validation before commit.
            // Later file health cannot retroactively reject a durable registration.
            return result
        } catch { throw issue(error) }
    }
    public func recording(_ id: RecordingID) async throws -> RegisteredRecording? {
        do { let (database, _) = try resources(); return try database.recording(id) }
        catch { throw issue(error) }
    }
    public func registration(for operation: OperationID) async throws -> RegisteredRecording? {
        do { let (database, _) = try resources(); return try database.registration(operation) }
        catch { throw issue(error) }
    }
    public func candidates(matching source: RecordingSource) async throws -> [LibraryCandidate] {
        do { let (database, _) = try resources(); try Self.validateSource(source); return try database.candidates(source) }
        catch { throw issue(error) }
    }
    public func registerMigrations(_ migrations: [LibraryMigrationRegistration]) async throws {
        do { let (database, _) = try resources(); try database.registerMigrations(migrations) }
        catch { throw issue(error) }
    }
    // C2 may call this before a request and again before publication. It checks
    // the existing root/identity now; it creates nothing and grants no card I/O.
    public func validateManagedRoot() async throws -> LibraryLayout {
        do {
            let (database, _) = try resources()
            try database.validate()
            return LibraryLayout(root: root)
        } catch { throw issue(error) }
    }
    public func close() async {
        let ownedDatabase = database, ownedLease = lease
        database = nil; lease = nil
        ownedDatabase?.close(); ownedLease?.release()
    }
    // Synchronous actor turn: no public connection, root lease or FD export.
    func withValidatedDatabase<Value: Sendable>(
        _ body: @Sendable (LibraryDatabase) throws -> Value
    ) throws -> Value {
        do {
            let (database, _) = try resources()
            return try body(database)
        } catch { throw issue(error) }
    }
    private func resources() throws -> (LibraryDatabase, LibraryRootLease) {
        guard let database, let lease else { throw StoreIssue.closed }
        try lease.validate()
        try database.requireUsable()
        return (database, lease)
    }
    static func validateSource(_ source: RecordingSource) throws {
        guard !source.verifiedSerial.isEmpty, !source.originalName.isEmpty, !source.recordedTime.isEmpty,
              source.byteCount > 0, source.byteCount <= 128 * 1024 * 1024 else { throw StoreIssue.invalidRequest }
    }
    private static func issue(_ error: any Error) -> StoreIssue { error as? StoreIssue ?? .storageUnavailable }
    private func issue(_ error: any Error) -> StoreIssue {
        database?.recordFailure(error)
        return Self.issue(error)
    }
}
