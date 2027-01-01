import Foundation
import KoeProtocol
import KoeSession
import KoeStore

/// One recording of one card, as the library compares them.
struct SourceKey: Hashable, Sendable {
    let serial: String
    let name: String
    let time: String
    let byteCount: UInt64

    init(_ source: TaskJournalSource) {
        serial = source.verifiedSerial
        name = source.originalName
        time = source.recordedTime // stored in its normal form
        byteCount = source.byteCount
    }

    init(_ target: LibraryCandidateTarget) {
        serial = target.verifiedSerial
        name = target.originalName
        time = target.normalizedRecordedTime
        byteCount = target.byteCount
    }
}

/// A download in the task history that did not end in the library.
struct EarlierDownload: Sendable {
    let batch: BatchID
    let item: ItemID
    /// `nil` when its turn never came.
    let attempt: AttemptID?
    let source: TaskJournalSource
    let isCancelled: Bool
    let isSaved: Bool

    /// What KoeKit needs to look past this one attempt, and no other.
    var retryScope: TaskJournalRetryScope? {
        attempt.map { TaskJournalRetryScope(batchID: batch, itemID: item, replacing: $0) }
    }
}

/// Reads the task history. It changes nothing.
struct EarlierDownloads: Sendable {
    /// Newest first.
    let all: [EarlierDownload]
    private let bySource: [SourceKey: [EarlierDownload]]

    init(_ library: KoeLibrary) async throws {
        let store = TaskJournalStore(library: library)
        var found: [EarlierDownload] = []
        for summary in try await store.batches() where summary.registeredCount < summary.itemCount {
            for item in try await store.history(for: summary.id)?.items ?? [] {
                guard !item.attempts.contains(where: { $0.reopenState == .registered }) else { continue }
                let attempt = item.attempts.last, last = attempt?.checkpoints.last
                found.append(EarlierDownload(
                    batch: summary.id, item: item.id, attempt: item.currentAttemptID, source: item.source,
                    isCancelled: last?.phase == .settled && last?.issue == .cancelled,
                    isSaved: attempt?.reopenState == .savedPendingRegistration))
            }
        }
        all = found
        bySource = Dictionary(grouping: found) { SourceKey($0.source) }
    }

    /// The download that a new one of this recording has to continue from, if any.
    ///
    /// An earlier attempt is continued even where KoeKit does not ask for it: its record
    /// would otherwise stay open next to the finished download. `nil` if there is none,
    /// or if what is known about it does not allow another attempt.
    func continued(_ entry: RecordingEntry, of card: IdentityEvidence, in library: KoeLibrary) async throws -> EarlierDownload? {
        let found = bySource[SourceKey(try LibraryCandidateTarget(source: card, entry: entry))] ?? []
        for earlier in found {
            guard let scope = earlier.retryScope else { continue }
            do {
                _ = try await LibraryCandidateInventory(library: library, retrying: scope).copies(for: entry, source: card)
                return earlier
            } catch LibraryCandidateIssue.needsRevalidation { continue }
        }
        return found.first { $0.attempt == nil }
    }
}

/// What KoeKit asks for local copies when recordings are chosen.
///
/// KoeKit takes this source once, when the connection is made, but a retry needs a scope
/// for its one recording. So this value stays the same and looks up the scope for each
/// question. The judgement is always KoeKit's own `LibraryCandidateInventory`.
actor CardCandidates: TargetedCandidateInventory {
    private var library: KoeLibrary?
    private var retries: [SourceKey: TaskJournalRetryScope] = [:]

    /// Uses the library that the batch has already opened. Asking `LibraryAccess` again
    /// could wait for a library that is being closed, which waits for this batch.
    func use(_ library: KoeLibrary, retrying retries: [SourceKey: TaskJournalRetryScope]) {
        self.library = library
        self.retries = retries
    }

    func clear() {
        library = nil
        retries = [:]
    }

    func copies() async throws -> [CandidateCopy] { throw LibraryCandidateIssue.targetRequired }

    func copies(for entry: RecordingEntry, source: IdentityEvidence) async throws -> [CandidateCopy] {
        // Without a library nothing is known. That must not look like "no copy".
        guard let library else { throw LibraryProblem.noAccess }
        let key = SourceKey(try LibraryCandidateTarget(source: source, entry: entry))
        let inventory = retries[key].map { LibraryCandidateInventory(library: library, retrying: $0) } ?? LibraryCandidateInventory(library: library)
        return try await inventory.copies(for: entry, source: source)
    }
}

/// What an earlier run of the app left behind.
struct DownloadRecovery: Sendable {
    let interrupted: [InterruptedDownload]
    /// Complete files that are in the library only since this check.
    let registered: Int
    /// The tasks without a registered file, also the cancelled ones.
    let unregistered: Set<ItemID>

    /// Local only: no card, no request. Complete files are registered, as ADR 0006 asks.
    ///
    /// Uses `LocalRepair` and not `reconcile()`. The latter also marks every attempt that
    /// ended before a request, and that mark outlives a later successful download.
    init(_ library: KoeLibrary) async throws {
        let before = try await library.recordings().count
        _ = try await LocalRepair(library: library).recheck()
        registered = max(0, try await library.recordings().count - before)
        let earlier = try await EarlierDownloads(library)
        unregistered = Set(earlier.all.map(\.item))
        interrupted = try await Self.interrupted(earlier, in: library)
    }

    static func interrupted(in library: KoeLibrary) async throws -> [InterruptedDownload] {
        try await interrupted(EarlierDownloads(library), in: library)
    }

    private static func interrupted(_ downloads: EarlierDownloads, in library: KoeLibrary) async throws -> [InterruptedDownload] {
        var found: [InterruptedDownload] = [], seen: Set<SourceKey> = []
        for earlier in downloads.all where !earlier.isCancelled {
            let source = earlier.source
            guard seen.insert(SourceKey(source)).inserted else { continue }
            let entry = RecordingEntry(index: "1", originalName: source.originalName, recordedTime: source.recordedTime, byteCount: source.byteCount)
            let target = try LibraryCandidateTarget(source: .verifiedSerial(source.verifiedSerial), entry: entry)
            guard try await library.candidateSnapshot(for: target).candidates.isEmpty else { continue } // downloaded since
            found.append(InterruptedDownload(id: earlier.item.rawValue, title: DownloadItem(entry).title, isSaved: earlier.isSaved))
        }
        return found
    }
}
