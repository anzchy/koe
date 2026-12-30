import Foundation

/// Notification routing only, NOT an owner registry or quiescence proof. A
/// receiver registers only while the real Queue's journal call actually reaches
/// it. Canonical custody remains exclusively in KoeStore's A implementation.
public final class DownloadLifecycleRetirementRoute: @unchecked Sendable {
    private let lock = NSLock()
    private var receivers: [ObjectIdentifier: any DownloadLifecycleRetirementReceiving] = [:]
    init() {}
    public func register(_ receiver: any DownloadLifecycleRetirementReceiving) throws {
        lock.lock(); defer { lock.unlock() }
        let identity = ObjectIdentifier(receiver)
        guard receivers[identity] != nil || receivers.count < 8 else { throw DownloadIssue.busy }
        receivers[identity] = receiver
    }
    private func snapshot() throws -> [any DownloadLifecycleRetirementReceiving] {
        lock.lock(); defer { lock.unlock() }
        guard !receivers.isEmpty else { throw DownloadIssue.stateUnknown }
        return Array(receivers.values)
    }
    func forward(_ proof: DownloadQueueRetirement) async throws {
        for receiver in try snapshot() { try await receiver.retireQueue(proof) }
    }
}
public enum DownloadLifecycleCallContext {
    @TaskLocal public static var retirementRoute: DownloadLifecycleRetirementRoute?
}
func downloadRecordLifecycle(_ journal: any DownloadLifecycleJournal, _ checkpoint: DownloadLifecycleCheckpoint,
                             route: DownloadLifecycleRetirementRoute?) async throws {
    if let route {
        try await DownloadLifecycleCallContext.$retirementRoute.withValue(route) {
            try await journal.record(checkpoint)
        }
    } else { try await journal.record(checkpoint) }
}
