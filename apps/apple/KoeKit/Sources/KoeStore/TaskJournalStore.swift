/// Explicit C4 schema activation. Opening a library alone does not enable C4.
/// This boundary does not record tasks, recover authorization, or send requests.
public struct TaskJournalStore: Sendable {
    private let library: KoeLibrary

    public init(library: KoeLibrary) { self.library = library }

    public func prepare() async throws {
        try await library.withValidatedDatabase { database in
            try database.ensureTaskJournalMigrations()
        }
    }
}
