import KoeProtocol
import KoeSession

// Composition over the ticket-01 contracts; no concrete connection/listing dependency.
public struct DownloadSelectionVerifier: Sendable {
    private let sessions: any SessionProviding
    private let lists: any ListProviding
    private let baseline: ListSnapshot
    public init(sessions: any SessionProviding, lists: any ListProviding, baseline: ListSnapshot) {
        self.sessions = sessions; self.lists = lists; self.baseline = baseline
    }
    public func check(_ request: DownloadRequest) async -> DownloadVerification { await check([request]) }
    // Several selections from one list share a single fresh read of that list.
    public func check(_ requests: [DownloadRequest]) async -> DownloadVerification {
        do {
            guard complete(baseline), let request = requests.first else { return .unknown }
            guard requests.allSatisfy({ $0.session == request.session }) else { return .changed }
            guard baseline.session == request.session, case .verifiedSerial(let serial) = request.session.identity, !serial.isEmpty else { return .changed }
            let currentSession = try await sessions.currentSession()
            guard currentSession == request.session else { return .changed }
            try await sessions.verify(request.session)
            let selected = try requests.map { try downloadMetadata($0.entry) }
            let originals = try baseline.entries.map(downloadMetadata).sorted { $0.originalName < $1.originalName }
            guard selected.allSatisfy({ item in originals.filter({ $0.originalName == item.originalName }).count == 1 && originals.contains(item) }),
                  Set(originals.map(\.originalName)).count == originals.count else { return .changed }
            let fresh = try await lists.revalidate(baseline)
            guard complete(fresh) else { return .unknown }
            let records = try fresh.entries.map(downloadMetadata).sorted { $0.originalName < $1.originalName }
            guard fresh.session == request.session, fresh.independentCount == baseline.independentCount, records == originals else { return .changed }
            try await sessions.verify(request.session)
            return .unchanged
        } catch let failure as ListingFailure {
            switch failure {
            case .sessionChanged, .selectionChanged, .unverifiedIdentity, .ambiguousCandidate, .countChanged: return .changed
            default: return .unknown // busy/incomplete/cancelled/stale/timeout is not proof of unchanged selection
            }
        } catch let failure as SessionFailure {
            switch failure {
            case .identityChanged, .staleSession, .listChanged: return .changed
            case .unavailable, .incompleteSnapshot: return .unknown
            }
        } catch { return .unknown }
    }
    private func complete(_ snapshot: ListSnapshot) -> Bool {
        guard snapshot.completeness == .complete, let count = snapshot.independentCount,
              (0...ReceiveLimits.maximumListCount).contains(count), snapshot.entries.count == count,
              snapshot.coveredRanges.count <= count,
              snapshot.coveredRanges.allSatisfy({ $0.lowerBound >= 1 && $0.upperBound <= count && $0.count <= 5 }) else { return false }
        return Set(snapshot.coveredRanges.flatMap(Array.init)) == (count == 0 ? Set<Int>() : Set(1...count))
    }
}
