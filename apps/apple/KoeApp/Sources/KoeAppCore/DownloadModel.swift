import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore
import Observation

/// The app's only download. Both pages read this one state.
///
/// Recordings are downloaded one by one. The next one is requested only after the last one
/// is registered and a complete list has shown that its original is still on the card.
@MainActor @Observable public final class DownloadModel {
    public private(set) var phase = DownloadPhase.idle
    /// The current or last batch, in the order of the download.
    public private(set) var items: [DownloadItem] = []
    public private(set) var current: DownloadItem.ID?
    /// Set from the request to stop the current recording until it has stopped.
    public private(set) var isCancellingCurrent = false
    /// Left behind by an earlier run of the app.
    public private(set) var interrupted: [InterruptedDownload] = []
    /// Complete files of an earlier run that were registered at this start.
    public private(set) var recovered = 0
    public private(set) var recoveryFailed = false
    /// Whether what an earlier run left behind is being looked at. This reads whole files,
    /// so it never runs during a batch: `start` waits for it, and `recover` for the batch.
    public private(set) var isRecovering = false
    /// The folder with the recordings, while a batch is active.
    public private(set) var folder: URL?
    public let progress: DownloadProgress

    /// Given to KoeKit when a card is connected.
    let candidates = CardCandidates()
    /// Called after each registered recording.
    @ObservationIgnored var onSaved: @MainActor () async -> Void = {}

    @ObservationIgnored private let library: LibraryAccess?
    @ObservationIgnored private let sleep: any IdleSleepBlocking
    @ObservationIgnored private let storage: DownloadStorage
    @ObservationIgnored private var card: CardModel?
    @ObservationIgnored private var connection: BluetoothCardAccess?
    @ObservationIgnored private var batch: DownloadBatch?
    /// The queue of the current recording. After a failure it is kept for a retry.
    @ObservationIgnored private var held: RecordingQueue?
    /// Queues that could not give the library back. Closing tries again.
    @ObservationIgnored private var bound: [RecordingQueue] = []
    @ObservationIgnored private var saved: [DownloadItem.ID: SavedCopy] = [:]
    /// The tasks of complete files that are not registered yet. `recover` may do that later.
    @ObservationIgnored private var unregistered: [DownloadItem.ID: ItemID] = [:]
    /// The queue that downloads the current recording now. Unlike `held` never the failed
    /// one, which a retry still needs until the new queue is approved.
    @ObservationIgnored private var cancellable: RecordingQueue?
    @ObservationIgnored private var isStopping = false
    @ObservationIgnored private var isClosed = false
    /// Whether the running step has the open library. See `stop`.
    @ObservationIgnored private var usesLibrary = false
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Asked for during a batch, which has to end first.
    @ObservationIgnored private var recoversLater = false
    /// The batch that waits for `isRecovering` to end.
    @ObservationIgnored private var waiting: CheckedContinuation<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var isDemo = false
    #endif

    init(library: LibraryAccess?, sleep: any IdleSleepBlocking = IdleSleepBlocker(), storage: DownloadStorage = DownloadStorage(),
         progress: DownloadProgress = DownloadProgress()) {
        self.library = library
        self.sleep = sleep
        self.storage = storage
        self.progress = progress
    }

    // MARK: What is going on

    /// From the user's start until the connection and the library were given back.
    public var isActive: Bool {
        switch phase {
        case .running, .paused, .stopping: true
        case .idle, .finished: false
        }
    }
    public var currentItem: DownloadItem? { items.first { $0.id == current } }
    /// Includes the current one.
    public var remainingCount: Int { items.filter { $0.result == .waiting || $0.result == .active }.count }
    public var savedCount: Int { items.filter(\.isInLibrary).count }
    public var unregisteredCount: Int { items.filter { $0.result == .savedNotRegistered }.count }

    public func canStart(from card: CardModel) -> Bool {
        !isActive && !isClosed && card.connectedCard != nil && card.list.choice != nil
    }

    public var canCancelCurrent: Bool {
        guard !isCancellingCurrent, currentItem?.result == .active, case .running(let step) = phase else { return false }
        return step == .checking || step == .receiving || step == .saving
    }

    // MARK: Starting

    /// Downloads what is chosen on the connected card.
    public func start(from card: CardModel) {
        guard canStart(from: card), let choice = card.list.choice else { return }
        #if DEBUG
        if isDemo { show(.running(.receiving)); return }
        #endif
        guard let library, let connection = card.beginDownload() else { return }
        self.card = card
        self.connection = connection
        items = choice.entries.map(DownloadItem.init)
        current = nil
        saved = [:]
        unregistered = [:]
        run(isRecovering ? .recovering : .preparing) { await self.begin(choice, over: connection, library) }
    }

    private func begin(_ choice: CardChoice, over connection: BluetoothCardAccess, _ access: LibraryAccess) async {
        await waitForRecovery()
        guard !isStopping else { await finish(.cancelled); return }
        phase = .running(.preparing)
        do {
            let library = try await access.library()
            usesLibrary = true
            guard !isStopping else { await finish(.cancelled); return }
            await releaseBound()
            let batch = try await DownloadBatch(choice, card: connection, library: library, candidates: candidates, storage: storage)
            self.batch = batch
            folder = LibraryLayout(root: await library.root).audioDirectory
            for index in items.indices where batch.plans[items[index].id] == nil { items[index].result = .alreadySaved }
        } catch is DownloadBatch.NothingToDownload {
            for index in items.indices { items[index].result = .alreadySaved }
            await finish(.completed)
            return
        } catch {
            // While stopping, the connection is closed on purpose.
            let isConnected = isStopping ? card?.holds(connection) == true : await card?.stillHolds(connection) == true
            await finish(.failed(Self.problem(beforeStart: error, isConnected: isConnected)))
            return
        }
        // From here on KoeKit closes the card's session itself. Until here a lost
        // connection was a real one.
        guard card?.handOver(connection) == true else { await finish(.failed(.connectionLost)); return }
        await goOn()
    }

    /// KoeKit has one word for many failed reads. Only the card's own state says whether the
    /// connection was lost.
    static func problem(beforeStart error: any Error, isConnected: Bool) -> DownloadProblem {
        switch error {
        case is LibraryProblem, is StoreIssue: .libraryUnavailable
        case is LibraryCandidateIssue, ListingFailure.inventoryFailure, ListingFailure.inventoryTimeout, ListingFailure.ambiguousCandidate: .libraryChanged
        case ListingFailure.selectionChanged, ListingFailure.countChanged, CardDownloadFailure.incompleteList: .listChanged
        case CardDownloadFailure.identityChanged, SessionFailure.identityChanged: .differentCard
        default: isConnected ? .checkFailed : .connectionLost
        }
    }

    // MARK: One by one

    private func goOn() async {
        while !isStopping, let next = items.firstIndex(where: { $0.result == .waiting }) {
            if let problem = await download(next, repeating: nil), !isStopping { pause(problem); return }
        }
        await finish(items.allSatisfy(\.isInLibrary) ? .completed : .partial)
    }

    /// `nil` when the next recording may be requested.
    private func download(_ index: Int, repeating earlier: RecordingQueue?) async -> DownloadProblem? {
        guard let batch, let plan = batch.plans[items[index].id] else { return .cannotRetry }
        current = items[index].id
        defer {
            progress.end()
            isCancellingCurrent = false
            cancellable = nil
        }
        // Asked before anything is written: a known change leaves no attempt behind.
        if let refusal = await batch.refusal() {
            if items[index].result == .active { items[index].result = .failed } // a retry
            return refusal
        }
        items[index].result = .active
        phase = .running(.checking)
        progress.begin(items[index].byteCount)
        let report: DownloadReport
        do {
            report = try await transfer(plan, in: batch, repeating: earlier)
        } catch {
            items[index].result = isStopping ? .waiting : .failed // nothing was requested yet
            if earlier != nil { return .cannotRetry }
            return error is StoreIssue ? .libraryUnavailable : .storage
        }
        switch report.attemptCopyFact {
        case .savedRegistered: return await confirm(index, report)
        case .savedRegistrationUnconfirmed, .savedWithoutLibrary:
            items[index].result = .savedNotRegistered
            unregistered[items[index].id] = plan.item
            return .notRegistered
        case .completeUnpublished:
            items[index].result = .failed
            return .notPublished
        case .noneFromThisAttempt:
            if report.download == .cancelled {
                items[index].result = .cancelled
                await retireHeld()
                try? await batch.cancel(plan) // refused if an attempt was recorded, which then says so itself
                return nil
            }
            items[index].result = .failed
            guard let held else { return .storage }
            return await batch.problem(of: held, plan: plan)
        }
    }

    private func transfer(_ plan: DownloadPlan, in batch: DownloadBatch, repeating earlier: RecordingQueue?) async throws -> DownloadReport {
        let (next, approval) = try await batch.queue(for: plan, repeats: earlier != nil)
        await storage.beforeApproval()
        if let earlier {
            do {
                // Ends the failed queue and takes over its one recording.
                try await next.journal.authorizeRetry(from: earlier.queue, item: earlier.id, approval: approval)
            } catch {
                await release(next)
                throw error // `held` is still the failed queue
            }
            held = next
        } else {
            do {
                if let previous = plan.previous {
                    try await next.journal.authorizeColdRetry(approval: approval, replacing: previous) // left by an earlier batch
                } else {
                    try await next.journal.approve([approval])
                }
            } catch {
                // Not `held`: a queue that was never approved cannot hand over to a retry.
                await release(next)
                throw error
            }
            held = next
        }
        guard !isStopping else { throw CancellationError() }
        cancellable = next
        // Asked for before there was a queue. It then ends without a request.
        if isCancellingCurrent { await next.queue.cancelItem(next.id) }

        let id = next.id, updates = await next.queue.updates(), results = await next.queue.events(for: id)
        // Away from the main actor: most of these events are single packets.
        let listener = Task.detached { [weak self] in
            for await update in updates {
                switch update {
                case .state(_, let state): await self?.changed(to: state, id)
                case .progress(let snapshot, _): await self?.received(snapshot.receivedBytes, id)
                case .bytesAccounted, .report, .issue: break
                }
            }
        }
        defer { listener.cancel() }
        try await next.queue.start()
        return try await Self.report(from: results)
    }

    private nonisolated static func report(from events: AsyncThrowingStream<DownloadEvent, any Error>) async throws -> DownloadReport {
        for try await event in events {
            if case .finished(let report) = event { return report }
        }
        throw DownloadIssue.stateUnknown
    }

    private func changed(to state: DownloadItemState, _ id: UUID) {
        guard held?.id == id else { return }
        switch state {
        case .receiving:
            if case .running = phase { phase = .running(.receiving) }
        case .validating:
            if case .running = phase { phase = .running(.saving) }
        case .cancelled where isStopping:
            // `cancelRemaining` alone would wait for the running list check.
            let connection = connection
            Task { await connection?.disconnect() }
        default: break
        }
    }

    private func received(_ bytes: UInt64, _ id: UUID) {
        guard held?.id == id, phase == .running(.receiving) else { return }
        progress.add(bytes)
    }

    // MARK: After a download

    /// For a registered recording. `nil` when the next one may be requested.
    private func confirm(_ index: Int, _ report: DownloadReport) async -> DownloadProblem? {
        isCancellingCurrent = false // too late: it is in the library
        if items[index].result != .saved {
            items[index].result = .saved
            // Not awaited: the library may find a problem and then waits for this batch to end.
            Task { [onSaved] in await onSaved() }
        }
        // Registered, but KoeKit could not tidy up after it. Only this queue can repeat that.
        guard let copy = SavedCopy(report.registration) else { return .cleanupUnfinished }
        saved[items[index].id] = copy
        await retireHeld()
        return await checkOriginal(index)
    }

    /// Reads the list once and looks for every original of this batch in it, not only for the
    /// current one: an earlier one may have gone since.
    private func checkOriginal(_ index: Int) async -> DownloadProblem? {
        guard let batch else { return .originalUnknown }
        if case .running = phase { phase = .running(.confirming) }
        let listed = await batch.list()
        for other in items.indices {
            guard let copy = saved[items[other].id] else { continue }
            let isListed = listed?.contains(items[other].id)
            // Without a list, or if it is still there, nothing is new about an earlier one.
            if other != index, isListed == nil || (isListed == true && items[other].original == .present) { continue }
            do {
                items[other].original = try await batch.observe(copy, isListed: isListed)
            } catch {
                items[other].original = .unknown // it could not be recorded, so it was not confirmed
            }
        }
        let originals = items.map(\.original)
        if originals.contains(.anomalous) { return .originalAnomalous }
        if originals.contains(.absent) { return .originalAbsent }
        // KoeKit reads no list of another card any more, so checking again could not help.
        if listed == nil, await batch.refusal() == .differentCard { return .differentCard }
        return items[index].original != .present || originals.contains(.unknown) ? .originalUnknown : nil
    }

    // MARK: After a problem

    private func pause(_ problem: DownloadProblem) {
        sleep.release()
        phase = .paused(problem)
    }

    /// Only the actions offered for the current problem do anything. Showing the folder is
    /// left to the view.
    public func perform(_ action: DownloadAction) {
        guard case .paused(let problem) = phase, problem.actions.contains(action) else { return }
        #if DEBUG
        if isDemo { show(action == .end ? .finished(.partial) : .running(.receiving)); return }
        #endif
        let index = items.firstIndex { $0.id == current }
        switch action {
        case .showFolder: break
        case .end: run(.confirming, phase: .stopping) { await self.finish(.partial) }
        case .retry:
            guard let index else { return }
            items[index].result = .active
            run(.checking) { await self.follow(await self.download(index, repeating: self.held)) }
        case .skip:
            guard let index else { return }
            items[index].result = .skipped
            run(.checking) {
                await self.retireHeld()
                await self.goOn()
            }
        case .register, .finishSaving:
            guard let index else { return }
            run(.saving) { await self.follow(await self.finishSaving(index)) }
        case .checkCard:
            guard let index else { return }
            run(.confirming) { await self.follow(await self.checkOriginal(index)) }
        }
    }

    private func follow(_ problem: DownloadProblem?) async {
        if let problem, !isStopping { pause(problem) } else { await goOn() }
    }

    /// Registers the complete file, or tidies up after a registered one. KoeKit looks up
    /// what is missing; nothing is requested from the card.
    private func finishSaving(_ index: Int) async -> DownloadProblem? {
        guard let held, let result = try? await held.queue.reconcileManaged(held.id), result.state == .registered,
              let report = await held.queue.report(for: held.id) else {
            return items[index].result == .saved ? .cleanupUnfinished : .notRegistered
        }
        return await confirm(index, report)
    }

    // MARK: Stopping

    /// Before its queue is ready the request is kept, and `transfer` follows it.
    public func cancelCurrent() {
        guard canCancelCurrent else { return }
        isCancellingCurrent = true
        if let cancellable { Task { await cancellable.queue.cancelItem(cancellable.id) } }
    }

    /// Ends the batch and the connection. Recordings in the library stay there.
    public func cancelAll() {
        guard isActive, !isStopping else { return }
        #if DEBUG
        if isDemo { show(.finished(.cancelled)); return }
        #endif
        if case .paused = phase {
            run(.confirming, phase: .stopping) { await self.finish(.cancelled) }
            return
        }
        isStopping = true
        phase = .stopping
        stopWaiting()
        let queue = held?.queue, connection = connection
        Task {
            // `changed(to:)` disconnects as soon as the queue has taken note. This one is
            // for a batch without a running queue, or one that is just saving a file.
            await queue?.cancelRemaining()
            await connection?.disconnect()
        }
    }

    /// Before the library is closed. Returns `false` if a queue still holds it, which a
    /// new opening would take for another program.
    ///
    /// A batch that does not have the library yet goes on: it gets the one that is opened
    /// next, or says that it could not be opened. Waiting for it here would never end,
    /// because it waits for this call.
    func stop() async -> Bool {
        if isActive, usesLibrary {
            cancelAll()
            await work?.value
        }
        await releaseBound()
        return !holdsLibrary
    }

    /// Whether a queue still has to give the library back.
    var holdsLibrary: Bool { held != nil || !bound.isEmpty }

    /// The same when quitting. Nothing starts after it.
    func close() async -> Bool {
        isClosed = true
        cancelAll()
        await work?.value
        return await stop()
    }

    private func finish(_ ending: DownloadEnding) async {
        let ending = isStopping ? .cancelled : ending
        phase = .stopping
        await retireHeld()
        for index in items.indices where items[index].result == .waiting || items[index].result == .active {
            let hadNoTurn = items[index].result == .waiting
            items[index].result = .cancelled
            // If this cannot be written, the next start shows the recording as interrupted.
            if hadNoTurn, let batch, let plan = batch.plans[items[index].id] { try? await batch.cancel(plan) }
        }
        await connection?.disconnect()
        await releaseBound() // a queue may have waited for the connection to end
        if let connection { card?.endDownload(over: connection) }
        await candidates.clear()
        // From the library already open: asking for it again could wait for its closing.
        if let batch, let found = try? await DownloadRecovery.interrupted(in: batch.library) { interrupted = found }
        sleep.release()
        card = nil
        connection = nil
        batch = nil
        current = nil
        usesLibrary = false
        isStopping = false
        phase = .finished(ending)
        if recoversLater {
            recoversLater = false
            Task { await recover() }
        }
    }

    private func retireHeld() async {
        guard let held else { return }
        await release(held)
        self.held = nil
    }

    private func release(_ queue: RecordingQueue) async {
        if !(await retire(queue)) { bound.append(queue) }
    }

    private func retire(_ queue: RecordingQueue) async -> Bool {
        guard await storage.allowsRetiring() else { return false }
        return await queue.retire()
    }

    private func releaseBound() async {
        for queue in bound where await retire(queue) {
            bound.removeAll { $0.id == queue.id } // others may have been added meanwhile
        }
    }

    private func run(_ step: DownloadStep, phase next: DownloadPhase? = nil, _ body: @escaping @MainActor () async -> Void) {
        phase = next ?? .running(step)
        sleep.hold()
        let previous = work
        work = Task {
            await previous?.value
            await body()
        }
    }

    /// Clears the result of the last batch from the pages.
    public func dismiss() {
        guard case .finished = phase else { return }
        phase = .idle
        items = []
    }

    // MARK: An earlier run

    /// Registers complete files that were left behind and finds unfinished downloads.
    /// Connects to nothing and downloads nothing. During a batch, also a paused one, it
    /// starts only after the batch has ended.
    public func recover() async {
        guard let library, !isClosed else { return }
        guard !isActive else { recoversLater = true; return }
        guard !isRecovering else { return }
        isRecovering = true
        var registered = 0
        do {
            let beforeRecovery = storage.beforeRecovery
            let found = try await library.use { library -> DownloadRecovery in
                await beforeRecovery()
                return try await DownloadRecovery(library)
            }
            registered = found.registered
            interrupted = found.interrupted
            recovered += registered
            // The last batch may still be shown with a file that was registered just now.
            for index in items.indices {
                guard let task = unregistered[items[index].id], !found.unregistered.contains(task) else { continue }
                items[index].result = .saved
            }
            recoveryFailed = false
        } catch {
            recoveryFailed = true
        }
        isRecovering = false
        stopWaiting()
        if registered > 0 { await onSaved() }
    }

    /// Returns when nothing is being looked at any more, or when the batch is cancelled.
    private func waitForRecovery() async {
        guard isRecovering, !isStopping else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    /// Whether a batch waits for `isRecovering` to end. For tests.
    var isWaiting: Bool { waiting != nil }

    private func stopWaiting() {
        waiting?.resume()
        waiting = nil
    }

    public func dismissRecovery() {
        interrupted = []
        recovered = 0
        recoveryFailed = false
    }

    /// Waits until the steps started so far have ended.
    func settle() async { await work?.value }

    #if DEBUG
    /// Shows a state without a card, a library or files.
    func show(_ phase: DownloadPhase, items: [DownloadItem]? = nil, current: DownloadItem.ID? = nil, isCancelling: Bool = false) {
        isDemo = true
        if let items {
            self.items = items
            self.current = current
        }
        isCancellingCurrent = isCancelling
        self.phase = phase
    }

    func show(interrupted: [InterruptedDownload], recovered: Int) {
        isDemo = true
        self.interrupted = interrupted
        self.recovered = recovered
    }
    #endif
}
