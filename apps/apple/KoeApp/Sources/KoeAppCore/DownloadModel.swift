import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore
import Observation

/// The app's only download. Both pages read this one state.
///
/// Recordings are downloaded one by one. The next one is requested only after the last one
/// is registered and a complete list has shown that its original is still on the card. Over
/// Wi-Fi the list cannot be read meanwhile: it is checked before the hotspot is opened, and
/// all originals after it was closed.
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
    public private(set) var recoveryFailed = false { didSet { if recoveryFailed { failedRecoveries += 1 } } }
    private(set) var failedRecoveries = 0
    /// What VoiceOver has read about the earlier run. Hidden and shown again, it is not news.
    private(set) var heardEarlier: Announcement?
    /// Whether what an earlier run left behind is being looked at. This reads whole files,
    /// so it never runs during a batch: `start` waits for it, and `recover` for the batch.
    public private(set) var isRecovering = false
    /// The folder with the recordings, while a batch is active.
    public private(set) var folder: URL?
    public let progress: DownloadProgress
    /// The batch uses Wi-Fi, until the user has agreed to go on over Bluetooth.
    public private(set) var isOverWiFi = false
    /// The user is asked whether the rest may be downloaded over Bluetooth.
    public private(set) var isConfirmingBluetooth = false
    /// The card did not confirm that its hotspot was closed. Only a later confirmation ends
    /// this, also in the next batch: that the user has dealt with it is not one.
    public private(set) var mayHotspotBeOpen = false

    /// Given to KoeKit when a card is connected.
    let candidates = CardCandidates()
    /// Called after each registered recording.
    @ObservationIgnored var onSaved: @MainActor () async -> Void = {}

    @ObservationIgnored private let library: LibraryAccess?
    @ObservationIgnored private let sleep: any IdleSleepBlocking
    @ObservationIgnored private let storage: DownloadStorage
    @ObservationIgnored private let route: WiFiRoute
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
    /// Guides the user to the card's hotspot. Only for a batch over Wi-Fi.
    private var network: NetworkSwitchModel?
    /// The card's serial number, for its hotspot login. Never shown.
    @ObservationIgnored private var account: String?
    /// The approved transfer, from its offer until its hotspot is over.
    @ObservationIgnored private var wifi: WiFiRun?
    /// From the offer until the hotspot was asked to close, or was not needed.
    @ObservationIgnored private var usesHotspot = false
    /// The user has ended the batch, which waits for the hotspot to close.
    @ObservationIgnored private var endsAfterHotspot = false
    /// What stopped the transfer. Shown after the originals have been checked.
    @ObservationIgnored private var wifiProblem: DownloadProblem?
    /// The app or the library is closing, so the originals are not looked at any more.
    @ObservationIgnored private var skipsOriginals = false
    /// Those who wait for `usesHotspot` to end.
    @ObservationIgnored private var hotspotWaiters: [CheckedContinuation<Void, Never>] = []
    /// The batch that waits for `isRecovering` to end.
    @ObservationIgnored private var waiting: CheckedContinuation<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var isDemo = false
    @ObservationIgnored private var demoCanCloseHotspot = false
    #endif

    init(library: LibraryAccess?, sleep: any IdleSleepBlocking = IdleSleepBlocker(), storage: DownloadStorage = DownloadStorage(),
         wifi route: WiFiRoute = WiFiRoute(), progress: DownloadProgress = DownloadProgress()) {
        self.library = library
        self.sleep = sleep
        self.storage = storage
        self.route = route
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
    /// Whether something is being checked or transferred. Not while the user decides.
    public var isTransferring: Bool {
        switch phase {
        case .idle, .running(.switching), .paused, .finished: false
        case .running, .stopping: true
        }
    }
    /// Whether the card can still be asked to close its hotspot, from the result of the switch.
    /// Nobody is told when that ends, so a page has to ask again.
    public var canCloseHotspot: Bool {
        #if DEBUG
        if isDemo { return demoCanCloseHotspot }
        #endif
        return network?.canCloseAgain == true
    }
    public var currentItem: DownloadItem? { items.first { $0.id == current } }
    /// Includes the current one, also if it has just failed.
    public var remainingCount: Int { remainingItems.count + items.filter { $0.result == .active }.count }
    public var savedCount: Int { items.filter(\.isInLibrary).count }
    public var unregisteredCount: Int { items.filter { $0.result == .savedNotRegistered }.count }

    public func canStart(from card: CardModel) -> Bool {
        !isActive && !isClosed && card.connectedCard != nil && card.list.choice != nil
    }

    /// Whether the menu may end the batch. Not while the window of `network` is open: during the
    /// transfer that has a button of its own, and otherwise the window has to be put aside first.
    public func canCancelAll(behind network: NetworkSwitchModel) -> Bool { isActive && !network.isPresented }

    public var canCancelCurrent: Bool {
        guard !isCancellingCurrent, currentItem?.result == .active, case .running(let step) = phase else { return false }
        return step == .checking || step == .requesting || step == .receiving || step == .saving
    }

    /// What the user can do about the current problem. Every one of them works now, except
    /// Wi-Fi while it is being prepared: it keeps its place, so that no other takes it over.
    public var actions: [DownloadAction] {
        guard case .paused(let problem) = phase else { return [] }
        guard isOverWiFi else { return problem.actions }
        // Nothing is requested again without the user saying over which connection.
        let offered = problem.actions.flatMap { $0 == .retry ? [DownloadAction.useWiFi, .useBluetooth] : [$0] }
        return offered.filter { action in
            switch action {
            case .useWiFi: canUseWiFi || network?.isPreparingLogin == true
            // The network is still being watched, and its result may ask the user to act.
            case .useBluetooth: network?.isSwitching != true
            case .skip: currentItem?.result == .failed || currentItem?.result == .unpublished
            default: true
            }
        }
    }

    public func canPerform(_ action: DownloadAction) -> Bool {
        actions.contains(action) && (action != .useWiFi || canUseWiFi)
    }

    private var canUseWiFi: Bool { network?.canOffer == true || isSimulated }

    /// A simulated batch has no switch of its own to ask.
    private var isSimulated: Bool {
        #if DEBUG
        return isDemo
        #else
        return false
        #endif
    }

    /// The recordings that a new transfer would request.
    public var remainingItems: [DownloadItem] { items.filter { $0.result == .waiting || ($0.id == current && $0.result == .failed) } }

    // MARK: Starting

    /// Whether the connected card can be used over Wi-Fi now.
    public func canStart(from card: CardModel, switching network: NetworkSwitchModel) -> Bool {
        canStart(from: card) && network.canOffer
    }

    /// Whether Wi-Fi is the first choice for the connected card. Also while it is being
    /// prepared, when it cannot be started again: Bluetooth must not take its place meanwhile.
    public func offersWiFi(from card: CardModel, switching network: NetworkSwitchModel) -> Bool {
        canStart(from: card) && (network.canOffer || network.isPreparingLogin)
    }

    /// Downloads what is chosen on the connected card, over its hotspot. The user is asked
    /// for the hotspot's login if it is not stored yet, and before the network changes. Until
    /// the login is there nothing has begun.
    public func start(from card: CardModel, switching network: NetworkSwitchModel) {
        guard canStart(from: card, switching: network) else { return }
        #if DEBUG
        if isDemo { launch(from: card, over: network); return }
        #endif
        guard case .verifiedSerial(let account)? = card.list.choice?.snapshot.session.identity else { return }
        self.network = network // Bluetooth may be started instead
        network.prepareLogin(for: account) {
            self.account = account
            self.launch(from: card, over: network)
        }
    }

    /// Downloads what is chosen on the connected card.
    public func start(from card: CardModel) { launch(from: card, over: nil) }

    private func launch(from card: CardModel, over network: NetworkSwitchModel?) {
        guard canStart(from: card), let choice = card.list.choice else { return }
        #if DEBUG
        if isDemo { show(.running(network == nil ? .receiving : .requesting), isOverWiFi: network != nil); return }
        #endif
        guard let library, let connection = card.beginDownload() else { return }
        self.card = card
        self.connection = connection
        self.network?.withdrawLogin()
        self.network = network
        isOverWiFi = network != nil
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
        if isOverWiFi { await offerWiFi() } else { await goOn() }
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
        guard !isOverWiFi else { await goOnAfterWiFi(); return }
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
        if !endsAfterHotspot { phase = .running(isOverWiFi ? .requesting : .checking) }
        progress.begin(items[index].byteCount)
        let report: DownloadReport
        do {
            report = try await transfer(plan, in: batch, repeating: earlier)
        } catch {
            items[index].result = isStopping || endsAfterHotspot ? .waiting : .failed // nothing was requested yet
            if earlier != nil { return .cannotRetry }
            return error is StoreIssue ? .libraryUnavailable : .storage
        }
        switch report.attemptCopyFact {
        case .savedRegistered: return await confirm(index, report)
        case .savedRegistrationUnconfirmed, .savedWithoutLibrary:
            items[index].result = .savedNotRegistered
            unregistered[items[index].id] = plan.item
            return .notRegistered
        case .completeUnpublished where isOverWiFi:
            items[index].result = .unpublished
            return .unpublished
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
            return await batch.problem(of: held, plan: plan, over: wifi?.transfer)
        }
    }

    private func transfer(_ plan: DownloadPlan, in batch: DownloadBatch, repeating earlier: RecordingQueue?) async throws -> DownloadReport {
        let (next, approval) = try await batch.queue(for: plan, repeats: earlier != nil, over: wifi?.transfer)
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
        guard !isStopping, !endsAfterHotspot else { throw CancellationError() }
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
        guard !isOverWiFi else {
            items[index].original = .pending
            try? await batch?.record(copy) // `checkOriginal` stores it again with what it finds
            return nil
        }
        return await checkOriginal(index)
    }

    /// Reads the list once and looks for every original of this batch in it, not only for the
    /// current one: an earlier one may have gone since. Without a current one it is the check
    /// of a whole batch over Wi-Fi.
    private func checkOriginal(_ index: Int?) async -> DownloadProblem? {
        guard let batch else { return .originalUnknown }
        if case .running = phase { phase = .running(index == nil ? .confirmingAll : .confirming) }
        let listed = await batch.list()
        for other in items.indices {
            guard let copy = saved[items[other].id] else { continue }
            let isListed = listed?.contains(items[other].id)
            // Without a list, or if it is still there, nothing is new about an earlier one.
            let isNew = other == index || items[other].original == .pending
            if !isNew, isListed == nil || (isListed == true && items[other].original == .present) { continue }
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
        if let index, items[index].original != .present { return .originalUnknown }
        return originals.contains(.unknown) ? .originalUnknown : nil
    }

    // MARK: Over Wi-Fi

    /// Checks the whole list once over Bluetooth. Only then is the user asked to switch.
    private func offerWiFi() async {
        guard !isStopping, let batch, let network else { await finish(.cancelled); return }
        phase = .running(.approving)
        let check = await batch.approve(remainingItems.compactMap { batch.plans[$0.id] }, over: route)
        guard !isStopping else { await finish(.cancelled); return }
        switch check {
        case .refused(let problem): pause(problem)
        case .approved(let transfer):
            let run = WiFiRun(transfer, for: self)
            wifi = run
            wifiProblem = nil
            usesHotspot = true
            sleep.release() // the user may take their time
            phase = .running(.switching)
            network.offer(run, account: transfer.account)
        }
    }

    /// The card can be reached. Returns when nothing is transferred any more.
    func transfer(over run: WiFiRun) async {
        guard wifi === run, !endsAfterHotspot else { return }
        self.run(.requesting) { await self.transferAll() }
        await withTaskCancellationHandler {
            await work?.value
        } onCancel: {
            Task { @MainActor in self.endTransfer(over: run) }
        }
    }

    private func transferAll() async {
        while !endsAfterHotspot, let item = remainingItems.first, let next = items.firstIndex(where: { $0.id == item.id }) {
            let isRetry = items[next].result == .failed
            if isRetry { items[next].result = .active }
            if let problem = await download(next, repeating: isRetry ? held : nil) {
                if !endsAfterHotspot { wifiProblem = problem }
                break
            }
        }
        if !endsAfterHotspot { phase = .running(.closing) }
    }

    /// The user has stopped the transfer, here or where the network is switched.
    private func endTransfer(over run: WiFiRun) {
        guard wifi === run, usesHotspot, !endsAfterHotspot else { return }
        endsAfterHotspot = true
        phase = .stopping
        let queue = held?.queue
        Task { await queue?.cancelRemaining() }
    }

    /// Why nothing was transferred, if `hotspotClosed` follows.
    func hotspotStopped(_ run: WiFiRun, _ problem: DownloadProblem) {
        if wifi === run { wifiProblem = problem }
    }

    /// Called after each attempt to close the hotspot. Until it `isOver`, the card's only
    /// connection is kept for another attempt, and its list cannot be read.
    func hotspotClosed(_ run: WiFiRun, _ end: HotspotEnd, isOver: Bool) {
        guard wifi === run else { return }
        // One that was not opened says nothing about an earlier one.
        if end != .notOpened { mayHotspotBeOpen = end != .closed }
        if isOver || skipsOriginals {
            wifi = nil
            self.run(.confirmingAll, phase: skipsOriginals ? .stopping : nil) { await self.goOnAfterWiFi() }
        } else {
            pause(.hotspotNotClosed)
        }
        hotspotEnded()
    }

    /// The network was not switched and the card was not asked for anything.
    func hotspotUnused(_ run: WiFiRun) {
        guard wifi === run else { return }
        wifi = nil
        if endsAfterHotspot {
            self.run(.confirmingAll, phase: .stopping) { await self.goOnAfterWiFi() }
        } else {
            pause(.wifiNotUsed)
        }
        hotspotEnded()
    }

    private func hotspotEnded() {
        usesHotspot = false
        for waiter in hotspotWaiters { waiter.resume() }
        hotspotWaiters = []
    }

    /// First the originals, then what stopped the transfer. What is left is never started
    /// here: that is for the user to decide.
    private func goOnAfterWiFi() async {
        if !isStopping, !skipsOriginals, items.contains(where: { $0.original == .pending }) {
            phase = .running(.confirmingAll)
            if let problem = await checkOriginal(nil), !isStopping { pause(problem); return }
        }
        if isStopping || endsAfterHotspot { await finish(.cancelled); return }
        if let problem = wifiProblem {
            wifiProblem = nil
            pause(problem)
        } else if !remainingItems.isEmpty {
            pause(.wifiStopped)
        } else {
            await finish(items.allSatisfy(\.isInLibrary) ? .completed : .partial)
        }
    }

    /// The user agreed to download the rest over Bluetooth. Saved recordings are not among it.
    public func confirmBluetooth() {
        guard isConfirmingBluetooth, actions.contains(.useBluetooth) else { return }
        isConfirmingBluetooth = false
        network?.withdrawLogin()
        #if DEBUG
        if isDemo { show(.running(.receiving)); return }
        #endif
        isOverWiFi = false
        run(.checking) {
            guard let failed = self.items.firstIndex(where: { $0.id == self.current && $0.result == .failed }) else { await self.goOn(); return }
            self.items[failed].result = .active
            await self.follow(await self.download(failed, repeating: self.held))
        }
    }

    /// Nothing remembers the question: only asking again can start Bluetooth.
    public func declineBluetooth() { isConfirmingBluetooth = false }

    // MARK: After a problem

    private func pause(_ problem: DownloadProblem) {
        isConfirmingBluetooth = false
        sleep.release()
        phase = .paused(problem)
    }

    /// Only the actions offered for the current problem do anything. Showing the folder is
    /// left to the view.
    public func perform(_ action: DownloadAction) {
        guard canPerform(action) else { return }
        if action == .useBluetooth { isConfirmingBluetooth = true; return }
        #if DEBUG
        if isDemo, action == .useWiFi { show(.running(.requesting), isOverWiFi: true); return }
        if isDemo { show(action == .end ? .finished(.partial) : .running(.receiving)); return }
        #endif
        let index = items.firstIndex { $0.id == current }
        if action != .useWiFi { network?.withdrawLogin() }
        switch action {
        case .showFolder, .useBluetooth: break
        case .useWiFi:
            guard let network, let account else { return }
            network.prepareLogin(for: account) {
                guard self.actions.contains(.useWiFi) else { return } // the batch has ended meanwhile
                self.run(.approving) { await self.offerWiFi() }
            }
        case .end: endPaused(.partial)
        case .retry:
            guard let index else { return }
            items[index].result = .active
            run(.checking) { await self.follow(await self.download(index, repeating: self.held)) }
        case .skip:
            guard let index else { return }
            if items[index].result != .unpublished { items[index].result = .skipped }
            run(.checking) {
                await self.retireHeld()
                await self.goOn()
            }
        case .register, .finishSaving:
            guard let index else { return }
            run(.saving) { await self.follow(await self.finishSaving(index)) }
        case .checkCard where isOverWiFi:
            let unclosed = wifi
            wifi = nil
            run(.confirmingAll) {
                await unclosed?.transfer.connection.end() // the list needs its connection
                await self.follow(await self.checkOriginal(nil))
            }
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
            network?.withdrawLogin()
            endPaused(.cancelled)
            return
        }
        if usesHotspot {
            guard !endsAfterHotspot, let wifi else { return }
            // Not `disconnect`: only this connection can switch the hotspot off.
            endTransfer(over: wifi)
            network?.cancel()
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
            skipsOriginals = true
            cancelAll()
            await ended()
        }
        await releaseBound()
        return !holdsLibrary
    }

    /// Whether a queue still has to give the library back.
    var holdsLibrary: Bool { held != nil || !bound.isEmpty }

    /// The same when quitting. Nothing starts after it.
    func close() async -> Bool {
        isClosed = true
        skipsOriginals = true
        cancelAll()
        await ended()
        return await stop()
    }

    private func ended() async {
        if usesHotspot { await withCheckedContinuation { hotspotWaiters.append($0) } }
        await work?.value
    }

    /// Nothing is running. The hotspot may still be asked to close once more, but its answer
    /// must not go on with a batch that has ended.
    private func endPaused(_ ending: DownloadEnding) {
        wifi = nil
        run(.confirming, phase: .stopping) { await self.finish(ending) }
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
        // Never looked at again, so it must not stay "to be checked".
        for index in items.indices where items[index].original == .pending {
            items[index].original = .unknown
            if let batch, let copy = saved[items[index].id] { _ = try? await batch.observe(copy, isListed: nil) }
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
        network = nil
        account = nil
        wifi = nil
        wifiProblem = nil
        isOverWiFi = false
        endsAfterHotspot = false
        skipsOriginals = false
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
        isConfirmingBluetooth = false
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

    /// `announcement` was given to VoiceOver.
    public func hasRead(earlier announcement: Announcement) { heardEarlier = announcement }

    public func dismissRecovery() {
        interrupted = []
        recovered = 0
        recoveryFailed = false
    }

    /// Waits until the steps started so far have ended.
    func settle() async { await work?.value }

    #if DEBUG
    /// Shows a state without a card, a library or files.
    func show(_ phase: DownloadPhase, items: [DownloadItem]? = nil, current: DownloadItem.ID? = nil, isCancelling: Bool = false,
              isOverWiFi: Bool = false, canCloseHotspot: Bool = false) {
        isDemo = true
        demoCanCloseHotspot = canCloseHotspot
        if let items {
            self.items = items
            self.current = current
        }
        self.isOverWiFi = isOverWiFi
        isCancellingCurrent = isCancelling
        self.phase = phase
    }

    func show(interrupted: [InterruptedDownload], recovered: Int, failed: Bool = false) {
        isDemo = true
        recoveryFailed = failed
        self.interrupted = interrupted
        self.recovered = recovered
    }
    #endif
}
