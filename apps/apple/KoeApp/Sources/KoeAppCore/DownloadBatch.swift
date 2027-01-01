import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

/// What is needed to download one recording, settled before the first request.
struct DownloadPlan: Sendable {
    let batch: BatchID
    let item: ItemID
    /// The attempt to continue from. `nil` for a first one.
    let previous: AttemptID?
    let selection: ListingSelection
}

/// A queue for one recording, until it has given the library back.
struct RecordingQueue: Sendable {
    let queue: DownloadQueue
    let id: UUID
    let journal: TaskJournalDownloadJournal
    let policy: DownloadRegistrationPolicy
    let faults: DownloadStorageFaultRecorder

    /// Ends every use of the library by this queue. `false` if KoeKit could not confirm it.
    func retire() async -> Bool {
        do {
            try await queue.retireLifecycle()
            return true
        } catch {
            // A write whose result was lost keeps the queue bound. Reading the result
            // settles that; nothing is written again.
            do {
                try await journal.resolveUnconfirmedJournal()
                try await queue.retireLifecycle()
                return true
            } catch { return false }
        }
    }
}

/// A file that this batch has put into the library.
struct SavedCopy: Sendable {
    let attempt: AttemptID
    let recording: RecordingID
    let copy: CopyID

    init?(_ registration: ManagedRegistrationAcknowledgement?) {
        guard let registration, registration.permitsContinuation, let recording = registration.recordingID,
              let copy = registration.copyID else { return nil }
        attempt = AttemptID(registration.attemptID)
        self.recording = RecordingID(recording)
        self.copy = CopyID(copy)
    }
}

/// How files are stored. Tests replace it to make a step fail; the app uses the defaults.
struct DownloadStorage: Sendable {
    var fault = DownloadDiskFault.none
    var policy: @Sendable (DownloadRegistrationPolicy) -> any ManagedDownloadPolicy = { $0 }
    /// Runs before the files of an earlier run are looked at. Tests hold that step here.
    var beforeRecovery: @Sendable () async -> Void = {}
    /// Runs when the queue of a recording was made, before it is approved.
    var beforeApproval: @Sendable () async -> Void = {}
    /// Runs before what the card's list said is stored. An error stands for one of the library.
    var beforeObserving: @Sendable () async throws -> Void = {}
    /// `false` stands for a queue that cannot give the library back yet.
    var allowsRetiring: @Sendable () async -> Bool = { true }
}

/// One confirmed choice and the KoeKit objects for it. It has no state of its own.
///
/// Each recording gets its own `DownloadQueue`, journal and task batch. A queue goes on by
/// itself after a success, and a retry ends the whole queue it came from. With one
/// recording in it there is nothing to go on to: the next request needs a new queue, and
/// `DownloadModel` makes that only after the card's list has been checked.
struct DownloadBatch: Sendable {
    let library: KoeLibrary
    let card: BluetoothCardAccess
    let plans: [CardRecording.ID: DownloadPlan]
    private let audio: URL
    private let source: any DownloadSource
    private let review: CardDownloadReview
    private let storage: DownloadStorage

    // MARK: Before the first request

    /// Compares the choice with the card and the library once, and writes one task for
    /// each recording, so that a later start of the app can show what was not finished.
    init(_ choice: CardChoice, card: BluetoothCardAccess, library: KoeLibrary, candidates: CardCandidates, storage: DownloadStorage) async throws {
        let earlier = try await EarlierDownloads(library), identity = choice.snapshot.session.identity
        var continued: [CardRecording.ID: EarlierDownload] = [:], retries: [SourceKey: TaskJournalRetryScope] = [:]
        for entry in choice.entries {
            guard let found = try await earlier.continued(entry, of: identity, in: library) else { continue }
            continued[entry.recordingID] = found
            if let scope = found.retryScope { retries[SourceKey(found.source)] = scope }
        }
        await candidates.use(library, retrying: retries)
        let selections = try await card.listing.prepareSelections(choice.entries)

        var plans: [CardRecording.ID: DownloadPlan] = [:]
        for (entry, selection) in zip(choice.entries, selections) where selection.downloadRequired {
            let id = entry.recordingID, found = continued[id]
            plans[id] = DownloadPlan(batch: found?.batch ?? BatchID(), item: found?.item ?? ItemID(), previous: found?.attempt, selection: selection)
        }
        guard !plans.isEmpty else { throw NothingToDownload() }

        audio = LibraryLayout(root: await library.root).audioDirectory
        let authorization = try CardDownloadAuthorization(
            snapshot: choice.snapshot, targets: selections.filter(\.downloadRequired).map(\.entry), outputDirectory: audio,
            confirmedTargets: true, confirmedOutput: true)
        source = try await card.makeDownloadSource(authorization)
        review = try await card.makeDownloadReview(authorization)

        let store = TaskJournalStore(library: library)
        try await store.prepare()
        for plan in plans.values where plan.previous == nil {
            try await store.createBatch(plan.batch, items: [TaskJournalItemSeed(id: plan.item, selection: plan.selection)])
        }
        self.library = library
        self.card = card
        self.plans = plans
        self.storage = storage
    }

    /// Every chosen recording has a verified copy already.
    struct NothingToDownload: Error {}

    // MARK: One recording

    /// KoeKit ends the authorization when the card or its list is no longer the chosen one.
    func refusal() async -> DownloadProblem? {
        do {
            _ = try await review.currentSession()
            return nil
        } catch SessionFailure.identityChanged {
            return .differentCard
        } catch {
            return .listChanged
        }
    }

    /// `repeats` is for a retry. It writes nothing and sends nothing.
    func queue(for plan: DownloadPlan, repeats: Bool) async throws -> (RecordingQueue, TaskJournalQueueApproval) {
        let selection = plan.selection, faults = DownloadStorageFaultRecorder()
        let mode: DownloadRegistrationMode = repeats || plan.previous != nil ? .manualRetry : .ordinary
        let policy = DownloadRegistrationPolicy(library: library, selections: [selection], sessions: review, lists: review,
                                                batchID: plan.batch, mode: mode)
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: plan.batch)
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: audio, fault: storage.fault, faultRecorder: faults),
                                  managedPolicy: DownloadStorageFaultPolicy(base: storage.policy(policy), recorder: faults), lifecycleJournal: journal)
        let id = try await queue.enqueue(DownloadRequest(session: selection.session, entry: selection.entry,
                                                         candidate: selection.candidate, forceDownload: selection.forceDownload))
        guard let waiting = await queue.snapshot().items.first else { throw DownloadIssue.stateUnknown }
        let approval = try TaskJournalQueueApproval(queued: waiting, selection: selection, stableItemID: plan.item, mode: mode)
        return (RecordingQueue(queue: queue, id: id, journal: journal, policy: policy, faults: faults), approval)
    }

    /// Why this recording was not downloaded.
    func problem(of failed: RecordingQueue, plan: DownloadPlan) async -> DownloadProblem {
        if let refusal = await refusal() { return refusal }
        if !canWrite { return .notWritable } // nothing else helps before this
        if let fault = failed.faults.records().first {
            switch fault.cause {
            case .insufficientSpace: return .noSpace(missingSpace(for: plan.selection.entry))
            case .accessDenied, .locationUnavailable: return .notWritable
            case .ioFailure, .unclassified: // KoeKit does not know the reason; the disk may show it
                return missingSpace(for: plan.selection.entry).map(DownloadProblem.noSpace) ?? .storage
            }
        }
        // KoeKit's queue uses one word for "refused by the check" and "sent, no answer".
        // Only the policy knows that the check refused, and then nothing was requested.
        let history = try? await TaskJournalStore(library: library).history(for: plan.batch)
        guard let attempt = history?.items.first(where: { $0.id == plan.item })?.attempts.last else { return .storage }
        if attempt.checkpoints.contains(where: { $0.phase == .receiving }) {
            return await failed.queue.failureHistory(for: failed.id).last == .invalidOgg ? .badContent : .interrupted
        }
        return await failed.policy.observation(for: attempt.id.rawValue)?.issue == nil ? .notAnswered : .checkFailed
    }

    private var canWrite: Bool { access(audio.path, W_OK | X_OK) == 0 }

    private func missingSpace(for entry: RecordingEntry) -> Int64? {
        guard let free = try? audio.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else { return nil }
        let missing = Int64(entry.byteCount) + Int64(DownloadStorageAllowance.stateWriteBytes) - Int64(free)
        return missing > 0 ? missing : nil
    }

    // MARK: After a download

    /// Reads the card's whole list. Without a complete one there is no evidence, so every
    /// failure is the same answer: `nil`.
    func list() async -> Set<CardRecording.ID>? {
        guard let listed = try? await card.snapshot(), listed.completeness == .complete else { return nil }
        return Set(listed.entries.map(\.recordingID))
    }

    /// Stores what the list said about one saved recording. KoeKit decides what that means.
    ///
    /// KoeKit calls a missing original anomalous only if it was listed `afterDownload` and is
    /// missing `afterReconnect` (ADR 0002). So every check counts as the one after the
    /// download until an original was listed, however often the list could not be read. What
    /// is stored decides, because that is also what KoeKit compares.
    func observe(_ saved: SavedCopy, isListed: Bool?) async throws -> CardOriginal {
        try await storage.beforeObserving()
        let store = RetentionObservationStore(library: library)
        try await store.recordDownload(RetentionDownloadRecord(attemptID: saved.attempt, download: .completeCopySaved,
                                                               recordingID: saved.recording, copyID: saved.copy))
        let evidence: RetentionObservationEvidence = switch isListed {
        case true?: .completeComparablePresent
        case false?: .completeComparableAbsent
        case nil: .unconfirmed
        }
        let earlier = try await store.history(for: saved.attempt)?.observations ?? []
        let wasListed = earlier.contains { $0.stage == .afterDownload && $0.evidence == .completeComparablePresent }
        let stage: RetentionObservationStage = !wasListed ? .afterDownload : isListed == false ? .afterReconnect : .readOnlyRecheck
        try await store.appendObservation(RetentionObservation(stage: stage, evidence: evidence), for: saved.attempt)
        switch try await store.history(for: saved.attempt)?.assessment.outcome {
        case .downloadSucceeded: return .present
        case .downloadSucceededOriginalAbsent: return .absent
        case .downloadSucceededCardAnomalous: return .anomalous
        case .downloadSucceededCardUnconfirmed, .downloadFailed, nil: return .unknown
        }
    }

    // MARK: Ending

    /// Settles a recording whose turn never came, because the user ended the batch.
    /// Otherwise the next start would call it interrupted.
    func cancel(_ plan: DownloadPlan) async throws {
        guard plan.previous == nil else { return } // an earlier attempt stays as it was
        let store = TaskJournalStore(library: library), runtime = UUID(), epoch = UUID(), attempt = AttemptID()
        let binding = try await store.startAttempt(in: plan.batch, item: TaskJournalItemSeed(id: plan.item, selection: plan.selection),
                                                   attemptID: attempt, runtimeItemID: runtime, processEpoch: epoch, mode: .ordinary, replacing: nil)
        let settled = try DownloadLifecycleCheckpoint(itemID: runtime, attemptID: attempt.rawValue, processEpoch: epoch, sequence: 2,
                                                      phase: .settled, effectiveBytes: 0, targetBytes: plan.selection.entry.byteCount, issue: .cancelled)
        try await store.record(settled, for: binding)
    }
}
