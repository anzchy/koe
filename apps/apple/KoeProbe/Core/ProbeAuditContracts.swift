import Foundation
import KoeProtocol
import KoeSession

// Implemented by the native owner in the other worktree. A snapshot must be a
// fresh complete read; reconnectAndSnapshot must explicitly reconnect and verify
// the same card. Implementations cooperate with cancellation and never download.
public protocol ProbeCardAuditing: Sendable {
    func snapshot() async throws -> ListSnapshot
    func reconnectAndSnapshot() async throws -> ListSnapshot
}
public enum ProbeAuditPoint: String, Sendable { case before, after, reconnected }
public struct ProbeAuditObservation: Sendable {
    public let point: ProbeAuditPoint
    public let at: Duration
    public let snapshot: ListSnapshot?
    public let issue: ProbeBatchIssue?
    public init(point: ProbeAuditPoint, at: Duration, snapshot: ListSnapshot?, issue: ProbeBatchIssue? = nil) {
        self.point = point; self.at = at; self.snapshot = snapshot; self.issue = issue
    }
}
public struct ProbeOriginalKey: Equatable, Hashable, Sendable {
    public let name: String
    public let normalizedTime: String
    public let byteCount: UInt64
    public init(_ entry: RecordingEntry) throws {
        let frame = try Frame(command: 0x43, body: Data("1,\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);".utf8)).encoded()
        guard let value = try ListResponse.decode(notifications: [frame], independentCount: 1).first else { throw ProbeBatchIssue.invalidSelection }
        name = value.originalName; normalizedTime = value.recordedTime; byteCount = value.byteCount
    }
}
public enum ProbeAuditRules {
    public static func catalog(_ snapshot: ListSnapshot) throws -> Set<ProbeOriginalKey> {
        guard case .verifiedSerial(let serial) = snapshot.session.identity, !serial.isEmpty,
              snapshot.session.firmware.advertisementVersion == "0.2.5",
              snapshot.session.firmware.deviceInformationVersion == "0.2.5" else { throw ProbeBatchIssue.identityChanged }
        guard snapshot.completeness == .complete, let count = snapshot.independentCount,
              (0...ReceiveLimits.maximumListCount).contains(count), snapshot.entries.count == count else { throw ProbeBatchIssue.incompleteSnapshot }
        var next = 1
        for range in snapshot.coveredRanges {
            guard range.lowerBound == next, range.upperBound <= count, range.count <= 5 else { throw ProbeBatchIssue.incompleteSnapshot }
            next = range.upperBound + 1
        }
        guard next == count + 1 else { throw ProbeBatchIssue.incompleteSnapshot }
        let keys: [ProbeOriginalKey]
        do { keys = try snapshot.entries.map(ProbeOriginalKey.init) } catch { throw ProbeBatchIssue.invalidSelection }
        guard Set(keys.map(\.name)).count == keys.count else { throw ProbeBatchIssue.ambiguousOriginal }
        return Set(keys)
    }
    public static func check(_ snapshot: ListSnapshot, against baseline: ListSnapshot) throws {
        guard snapshot.session.identity == baseline.session.identity else { throw ProbeBatchIssue.identityChanged }
        guard try catalog(snapshot) == catalog(baseline) else { throw ProbeBatchIssue.catalogChanged }
    }
}
