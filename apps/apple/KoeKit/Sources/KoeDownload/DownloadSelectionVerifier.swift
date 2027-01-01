import KoeProtocol
import KoeSession

// Composition over the ticket-01 contracts; no concrete connection/listing dependency.
public struct DownloadSelectionVerifier: Sendable {
    private let sessions: any SessionProviding
    private let lists: any ListProviding
    let baseline: ListSnapshot
    public init(sessions: any SessionProviding, lists: any ListProviding, baseline: ListSnapshot) {
        self.sessions = sessions; self.lists = lists; self.baseline = baseline
    }
    public func check(_ request: DownloadRequest) async -> DownloadVerification { await check([request]) }
    // Several selections from one list share a single fresh read of that list.
    public func check(_ requests: [DownloadRequest]) async -> DownloadVerification {
        do {
            if let refused = try await refusal(of: requests) { return refused }
            guard let request = requests.first else { return .unknown }
            let originals = try baseline.entries.map(ListResponse.listed).sorted { $0.originalName < $1.originalName }
            let fresh = try await lists.revalidate(baseline)
            guard complete(fresh) else { return .unknown }
            let records = try fresh.entries.map(ListResponse.listed).sorted { $0.originalName < $1.originalName }
            guard fresh.session == request.session, fresh.independentCount == baseline.independentCount, records == originals else { return .changed }
            try await sessions.verify(request.session)
            return .unchanged
        } catch { return Self.result(of: error) }
    }
    // The rules above that come before the list read, and nothing else: an ended session
    // or authorization is refused at once, without asking for a list. Nil only means that
    // nothing speaks against the request yet. It is never proof of an unchanged list.
    package func refusalWithoutListRead(_ request: DownloadRequest) async -> DownloadVerification? {
        do { return try await refusal(of: [request]) } catch { return Self.result(of: error) }
    }
    private func refusal(of requests: [DownloadRequest]) async throws -> DownloadVerification? {
        guard complete(baseline), let request = requests.first else { return .unknown }
        guard requests.allSatisfy({ $0.session == request.session }) else { return .changed }
        guard baseline.session == request.session, case .verifiedSerial(let serial) = request.session.identity, !serial.isEmpty else { return .changed }
        let currentSession = try await sessions.currentSession()
        guard currentSession == request.session else { return .changed }
        try await sessions.verify(request.session)
        let selected = try requests.map { try downloadMetadata($0.entry) }
        let originals = try baseline.entries.map(ListResponse.listed)
        guard selected.allSatisfy({ item in originals.filter({ $0.originalName == item.originalName }).count == 1 && originals.contains(item) }),
              Set(originals.map(\.originalName)).count == originals.count else { return .changed }
        return nil
    }
    private static func result(of error: any Error) -> DownloadVerification {
        switch error {
        case let failure as ListingFailure:
            switch failure {
            case .sessionChanged, .selectionChanged, .unverifiedIdentity, .ambiguousCandidate, .countChanged: return .changed
            default: return .unknown // busy/incomplete/cancelled/stale/timeout is not proof of unchanged selection
            }
        case let failure as SessionFailure:
            switch failure {
            case .identityChanged, .staleSession, .listChanged: return .changed
            case .unavailable, .incompleteSnapshot: return .unknown
            }
        default: return .unknown
        }
    }
    private func complete(_ snapshot: ListSnapshot) -> Bool {
        guard snapshot.completeness == .complete, let count = snapshot.independentCount,
              (0...ReceiveLimits.maximumListCount).contains(count), snapshot.entries.count == count,
              snapshot.coveredRanges.count <= count,
              snapshot.coveredRanges.allSatisfy({ $0.lowerBound >= 1 && $0.upperBound <= count && $0.count <= 5 }) else { return false }
        return Set(snapshot.coveredRanges.flatMap(Array.init)) == (count == 0 ? Set<Int>() : Set(1...count))
    }
}
