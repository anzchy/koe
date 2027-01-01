#if DEBUG
/// Forgets everything when the App ends. For tests and the demo mode.
actor MemoryCredentialStore: CredentialStore {
    enum Operation { case read, write }

    private var values: [CredentialKind: [String: CredentialValue]]
    private var failsReads = false
    private var failsWrites = false
    private(set) var writes = 0
    private(set) var reads = 0
    private var held: Operation?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// How many calls are being held.
    var waiting: Int { waiters.count }

    init(_ values: [CredentialKind: [String: CredentialValue]] = [:], failsReads: Bool = false, failsWrites: Bool = false) {
        self.values = values
        self.failsReads = failsReads
        self.failsWrites = failsWrites
    }

    func set(failsReads: Bool) { self.failsReads = failsReads }
    func set(failsWrites: Bool) { self.failsWrites = failsWrites }

    /// Keeps these calls waiting, as a question from the system would, until `release`.
    func hold(_ operation: Operation) { held = operation }

    func release() {
        held = nil
        let waiters = self.waiters
        self.waiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func pass(_ operation: Operation) async {
        guard held == operation else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func accounts(_ kind: CredentialKind) async throws -> [String] {
        reads += 1
        await pass(.read)
        if failsReads { throw CredentialFailure(status: -1) }
        return Array((values[kind] ?? [:]).keys)
    }

    func read(_ kind: CredentialKind, account: String) async throws -> CredentialValue? {
        reads += 1
        await pass(.read)
        if failsReads { throw CredentialFailure(status: -1) }
        return values[kind]?[account]
    }

    func write(_ value: CredentialValue, _ kind: CredentialKind, account: String) async throws {
        await pass(.write)
        if failsWrites { throw CredentialFailure(status: -1) }
        writes += 1
        values[kind, default: [:]][account] = value
    }
}
#endif
