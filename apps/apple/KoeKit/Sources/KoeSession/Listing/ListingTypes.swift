import Foundation
import KoeProtocol

public struct ListingRequest: Equatable, Sendable {
    public let id: UUID
    public let session: SessionContext
    // Permission to end the window, and with it the connection, once the reply is
    // complete. Without it the whole window is read and the connection stays observed.
    public let mayEndEarly: Bool
    public init(id: UUID = UUID(), session: SessionContext, mayEndEarly: Bool = false) {
        self.id = id; self.session = session; self.mayEndEarly = mayEndEarly
    }
}

public struct ListingCountReply: Sendable {
    public let request: ListingRequest
    public let count: Int?
    public init(request: ListingRequest, count: Int?) { self.request = request; self.count = count }
}

public struct ListingWindowRequest: Equatable, Sendable {
    public let binding: ListingRequest
    public let range: ClosedRange<Int>
    // The rows of every earlier page, so that an adapter can tell repeated rows from new
    // ones. Nil means that the requester did not say: the page then has no early end,
    // whatever `binding` permits.
    public let previous: [RecordingEntry]?
    public init(binding: ListingRequest, range: ClosedRange<Int>, previous: [RecordingEntry]? = nil) {
        self.binding = binding; self.range = range; self.previous = previous
    }
}

public struct ListingWindowReply: Sendable {
    public let request: ListingWindowRequest
    public let notifications: [Data]
    public let windowEnded: Bool
    public init(request: ListingWindowRequest, notifications: [Data], windowEnded: Bool = true) {
        self.request = request; self.notifications = notifications; self.windowEnded = windowEnded
    }
}

// Offline/session-independent seam. Each operation must cooperate with cancellation.
// A reply includes the whole bounded response window, including late errors, unless the
// request has `mayEndEarly` and strict decoding already accepts the reply as complete. A
// first successful list frame alone is not a window-end indication. An adapter that wraps
// another one passes the request on unchanged. No BLE or credentials here.
public protocol ListingAdapter: Sendable {
    func independentCount(_ request: ListingRequest) async throws -> ListingCountReply
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply
}

// Implementations must throw on cancellation so a timed-out lookup can finish.
// Output metadata is validated/normalized before matching, never used for file I/O.
public protocol CandidateInventory: Sendable {
    func copies() async throws -> [CandidateCopy]
}

// Additive C3 seam: selected metadata and current verified source, not an ID.
// A pending selected target must throw; omitting it as .none would authorize a
// new download. Whole-inventory implementations remain source-compatible.
public protocol TargetedCandidateInventory: CandidateInventory {
    func copies(for entry: RecordingEntry, source: IdentityEvidence) async throws -> [CandidateCopy]
}

public struct SuppliedCandidateInventory: CandidateInventory {
    private let values: [CandidateCopy]
    public init(_ values: [CandidateCopy] = []) { self.values = values }
    public func copies() async throws -> [CandidateCopy] { values }
}

public enum ListingFailure: Error, Equatable, Sendable {
    case unknownCount, countLimit, countChanged, staleResponse, unfinishedWindow
    case protocolFailure(ProtocolFailure), transportFailure, sessionChanged, inventoryFailure, inventoryTimeout
    case busy, invalidated, invalidConfiguration, unverifiedIdentity, incomplete, selectionChanged, ambiguousCandidate
    /// Listed, but larger than `ReceiveLimits.maximumFileBytes`. The view stays valid.
    case exceedsFileLimit
}

public struct ListingReadResult: Sendable {
    public let snapshot: ListSnapshot
    public let failure: ListingFailure?
    public var isDownloadReady: Bool {
        guard failure == nil, snapshot.completeness == .complete,
              case .verifiedSerial(let serial) = snapshot.session.identity else { return false }
        return !serial.isEmpty
    }
}

public enum ListingDeadlineKind: Sendable { case response, inventory }
public protocol ListingDeadline: Sendable {
    func wait(for duration: Duration, kind: ListingDeadlineKind) async throws
}
public struct ContinuousListingDeadline: ListingDeadline {
    public init() {}
    public func wait(for duration: Duration, kind: ListingDeadlineKind) async throws { try await ContinuousClock().sleep(for: duration) }
}

public struct ListingConfiguration: Sendable {
    public let windowSize: Int
    public let responseTimeout: Duration
    public let deadline: any ListingDeadline
    public init(windowSize: Int = ReceiveLimits.maximumWindowCount, responseTimeout: Duration = .seconds(10), deadline: any ListingDeadline = ContinuousListingDeadline()) {
        self.windowSize = windowSize; self.responseTimeout = responseTimeout; self.deadline = deadline
    }
}

// Minted from the explicitly read user view. Its immutable snapshot/session and
// force choice cannot be silently rebound by a later validation or refresh.
public struct ListingSelectionIntent: Equatable, Sendable {
    public let snapshot: ListSnapshot
    public let entry: RecordingEntry
    public let forceDownload: Bool
    let viewID: UUID
}

// Pre-download instructions only: index is the freshly resolved temporary index;
// content comparison/cleanup belongs to 04. No title/transcript restoration or DB I/O.
public struct ListingSelection: Equatable, Sendable {
    public let userSnapshot: ListSnapshot
    public let session: SessionContext
    public let forceDownload: Bool
    public let entry: RecordingEntry
    public let source: IdentityEvidence
    public let candidate: CandidateMatch
    public let downloadRequired: Bool
    public let preserveExistingUserEdits: Bool
    public let restoreDeletedUserEdits: Bool
    public let keepSourceIndependent: Bool
    public let retainNewIfCandidateUnavailable: Bool
}
