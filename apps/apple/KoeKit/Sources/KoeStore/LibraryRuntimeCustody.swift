import Foundation

// Internal, non-Codable, opaque identities. None is a transport grant. Only
// the canonical custody instance for an actually acquired lease constructs them.
final class LibraryTaskRuntimeOwner: Sendable {
    fileprivate let custody: LibraryRuntimeCustody
    fileprivate init(_ custody: LibraryRuntimeCustody) { self.custody = custody }
}
final class LibraryTaskActivity: Sendable {
    fileprivate let custody: LibraryRuntimeCustody
    fileprivate let owner: LibraryTaskRuntimeOwner
    fileprivate let pin: UUID
    fileprivate init(_ custody: LibraryRuntimeCustody, owner: LibraryTaskRuntimeOwner, pin: UUID) {
        self.custody = custody; self.owner = owner; self.pin = pin
    }
    // No deinit retirement: a dropped wrapper is not proof the Queue stopped.
}
final class LibraryTaskRuntimeCall: Sendable {
    fileprivate let activity: LibraryTaskActivity
    fileprivate let id = UUID()
    fileprivate init(_ activity: LibraryTaskActivity) { self.activity = activity }
    // No deinit acknowledgement: a lost return must leave custody blocked.
}
final class LibraryTaskQuiescence: Sendable {
    fileprivate let custody: LibraryRuntimeCustody
    fileprivate let owner: LibraryTaskRuntimeOwner
    fileprivate let pin: UUID
    fileprivate init(_ custody: LibraryRuntimeCustody, owner: LibraryTaskRuntimeOwner, pin: UUID) {
        self.custody = custody; self.owner = owner; self.pin = pin
    }
    // Safe only before promotion: no effect is allowed to start on a reservation.
    // If it was promoted, its old pin cannot cancel the resulting activity.
    deinit { custody.abandonReservation(pin: pin, owner: owner) }
}
struct LibraryTaskPromotion<Value: Sendable>: Sendable {
    let activity: LibraryTaskActivity
    let result: Result<Value, StoreIssue>
    // On a failed/unknown first write, retain this exact call until the actual
    // owner has resolved its durable result. Never retire just because it threw.
    let unresolvedCall: LibraryTaskRuntimeCall?
}

// One instance per KoeLibrary and its actual RootLease. No global registry,
// history/epoch proof, persistent authorization, raw DB/Row or exported FD.
final class LibraryRuntimeCustody: @unchecked Sendable {
    private let lease: LibraryRootLease
    private let lock = NSLock()
    private var activities: [UUID: LibraryTaskActivity] = [:]
    private var calls: [UUID: LibraryTaskRuntimeCall] = [:]
    private var reservation: (pin: UUID, owner: LibraryTaskRuntimeOwner)?
    init(lease: LibraryRootLease) { self.lease = lease }

    func makeOwner() throws -> LibraryTaskRuntimeOwner {
        lock.lock(); defer { lock.unlock() }
        try lease.validate()
        return LibraryTaskRuntimeOwner(self)
    }
    private func requireOwner(_ owner: LibraryTaskRuntimeOwner) throws {
        guard owner.custody === self else { throw StoreIssue.operationConflict }
    }
    private func requireActivity(_ token: LibraryTaskActivity, owner: LibraryTaskRuntimeOwner) throws {
        try requireOwner(owner)
        guard token.custody === self, token.owner === owner, activities[token.pin] === token else { throw StoreIssue.operationConflict }
    }
    func begin(owner: LibraryTaskRuntimeOwner) throws -> LibraryTaskActivity {
        lock.lock(); defer { lock.unlock() }
        try requireOwner(owner)
        guard reservation == nil, !activities.values.contains(where: { $0.owner === owner }) else { throw StoreIssue.writerBusy }
        let token = LibraryTaskActivity(self, owner: owner, pin: UUID())
        try lease.pinTaskRuntime(token.pin)
        activities[token.pin] = token // strong custody until explicit actual retirement
        return token
    }
    func reserve(owner: LibraryTaskRuntimeOwner) throws -> LibraryTaskQuiescence {
        lock.lock(); defer { lock.unlock() }
        try requireOwner(owner)
        guard activities.isEmpty, reservation == nil else { throw StoreIssue.writerBusy }
        let pin = UUID()
        try lease.pinTaskRuntime(pin)
        reservation = (pin, owner)
        return LibraryTaskQuiescence(self, owner: owner, pin: pin)
    }
    private func requireReservation(_ token: LibraryTaskQuiescence, owner: LibraryTaskRuntimeOwner) throws {
        try requireOwner(owner)
        guard token.custody === self, token.owner === owner,
              reservation?.pin == token.pin, reservation?.owner === owner,
              activities.isEmpty else { throw StoreIssue.operationConflict }
    }
    func cancel(_ token: LibraryTaskQuiescence, owner: LibraryTaskRuntimeOwner) throws {
        // ARC cleanup must run after the nonrecursive custody mutex unlocks.
        try withExtendedLifetime(token) {
            lock.lock(); defer { lock.unlock() }
            try requireReservation(token, owner: owner)
            reservation = nil
            lease.returnTaskRuntimePin(token.pin)
        }
    }
    fileprivate func abandonReservation(pin: UUID, owner: LibraryTaskRuntimeOwner) {
        lock.lock(); defer { lock.unlock() }
        guard owner.custody === self, reservation?.pin == pin, reservation?.owner === owner else { return }
        reservation = nil
        lease.returnTaskRuntimePin(pin)
    }
    func promote(_ token: LibraryTaskQuiescence, owner: LibraryTaskRuntimeOwner) throws -> (LibraryTaskActivity, LibraryTaskRuntimeCall) {
        try withExtendedLifetime(token) {
            lock.lock(); defer { lock.unlock() }
            try requireReservation(token, owner: owner)
            try lease.validate()
            // Same held OS pin, no unlock/relock or check-release-start window.
            let active = LibraryTaskActivity(self, owner: owner, pin: token.pin)
            let call = LibraryTaskRuntimeCall(active)
            reservation = nil; activities[active.pin] = active; calls[call.id] = call
            return (active, call)
        }
    }
    func beginCall(_ token: LibraryTaskActivity, owner: LibraryTaskRuntimeOwner) throws -> LibraryTaskRuntimeCall {
        lock.lock(); defer { lock.unlock() }
        try requireActivity(token, owner: owner)
        try lease.validate()
        let call = LibraryTaskRuntimeCall(token); calls[call.id] = call
        return call
    }
    func completeCall(_ call: LibraryTaskRuntimeCall, owner: LibraryTaskRuntimeOwner) throws {
        lock.lock(); defer { lock.unlock() }
        try requireActivity(call.activity, owner: owner)
        guard calls[call.id] === call else { throw StoreIssue.operationConflict }
        calls.removeValue(forKey: call.id)
        // Returning a confirmed call is cleanup and remains possible after close.
    }
    func retire(_ token: LibraryTaskActivity, owner: LibraryTaskRuntimeOwner) throws {
        lock.lock(); defer { lock.unlock() }
        try requireActivity(token, owner: owner)
        guard !calls.values.contains(where: { $0.activity === token }) else { throw StoreIssue.writerBusy }
        activities.removeValue(forKey: token.pin)
        lease.returnTaskRuntimePin(token.pin)
    }
}
