#if DEBUG
/// Forgets everything when the App ends. For tests and the demo mode.
actor MemoryCredentialStore: CredentialStore {
    private var values: [CredentialKind: [String: CredentialValue]]
    private var failsReads = false
    private var failsWrites = false
    private(set) var writes = 0

    init(_ values: [CredentialKind: [String: CredentialValue]] = [:], failsReads: Bool = false, failsWrites: Bool = false) {
        self.values = values
        self.failsReads = failsReads
        self.failsWrites = failsWrites
    }

    func set(failsReads: Bool) { self.failsReads = failsReads }
    func set(failsWrites: Bool) { self.failsWrites = failsWrites }

    func accounts(_ kind: CredentialKind) throws -> [String] {
        if failsReads { throw CredentialFailure(status: -1) }
        return Array((values[kind] ?? [:]).keys)
    }

    func read(_ kind: CredentialKind, account: String) throws -> CredentialValue? {
        if failsReads { throw CredentialFailure(status: -1) }
        return values[kind]?[account]
    }

    func write(_ value: CredentialValue, _ kind: CredentialKind, account: String) throws {
        if failsWrites { throw CredentialFailure(status: -1) }
        writes += 1
        values[kind, default: [:]][account] = value
    }
}
#endif
