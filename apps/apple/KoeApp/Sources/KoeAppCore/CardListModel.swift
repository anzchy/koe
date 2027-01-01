import Foundation
import KoeProtocol
import KoeSession
import Observation

/// Why there is no complete list, although the card is still connected.
public enum CardListProblem: CaseIterable, Sendable {
    case incomplete, timeout, changed, tooMany, interrupted

    init(_ failure: ListingFailure?) {
        switch failure ?? .incomplete {
        case .protocolFailure(.timeout), .unknownCount: self = .timeout
        case .countChanged: self = .changed
        case .countLimit: self = .tooMany
        case .sessionChanged, .transportFailure, .invalidated, .busy: self = .interrupted
        default: self = .incomplete
        }
    }
}

/// The recordings the user has chosen, and the complete list they were chosen from.
/// This is what a download starts with.
public struct CardChoice: Equatable, Sendable {
    let snapshot: ListSnapshot
    /// Entries of `snapshot`, in the order shown.
    let entries: [RecordingEntry]
    public var count: Int { entries.count }
    public var byteCount: UInt64 { entries.reduce(0) { $0 + $1.byteCount } }
}

/// The recordings on the connected card and the ones chosen from them.
///
/// KoeKit decides whether a list is complete, and the library what was downloaded.
/// Only when both have answered can anything be selected. The reading belongs to this
/// object and not to a view: cancelling it would end the connection to the card.
@MainActor @Observable public final class CardListModel {
    public enum State: Equatable, Sendable { case unread, reading, complete, failed(CardListProblem) }
    public enum Library: Equatable, Sendable { case unknown, checking, known, failed(LibraryProblem) }

    public private(set) var state = State.unread
    public private(set) var library = Library.unknown
    public private(set) var sections: [CardSection] = []
    /// Newest first. While reading again these are still the earlier ones.
    public private(set) var recordings: [CardRecording] = []

    private var reader: (any CardListReader)?
    /// A download uses the connection: the list can be seen, but not read or chosen from.
    public private(set) var isLocked = false
    /// Kept while nothing can be selected, for example during a refresh.
    private var picked: Set<CardRecording.ID> = []
    @ObservationIgnored private var snapshot: ListSnapshot?
    /// Not private, so that tests can see what was handed over.
    @ObservationIgnored let copies: (any CardCopySource)?
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Changes with every step, so that the result of an older one is recognized.
    @ObservationIgnored private var step = 0
    @ObservationIgnored private var work: Task<Void, Never>?

    init(copies: (any CardCopySource)?, now: @escaping @Sendable () -> Date = { CardTime.now() }) {
        self.copies = copies
        self.now = now
    }

    // MARK: Connection

    /// Called once a card is connected. Reads nothing yet.
    func begin(with reader: any CardListReader) {
        end()
        self.reader = reader
    }

    /// Called when a download has taken over what was chosen here.
    func lock() { isLocked = true }

    /// Forgets the card, its recordings and the selection at once.
    func end() {
        step += 1
        work?.cancel()
        work = nil
        reader = nil
        isLocked = false
        snapshot = nil
        picked = []
        show([])
        library = .unknown
        state = .unread
    }

    // MARK: Reading

    public var canRefresh: Bool { reader != nil && state != .reading && !isLocked }

    /// Reads the list of a newly connected card. Called when its page appears.
    public func load() {
        if state == .unread { refresh() }
    }

    public func refresh() {
        guard let reader, canRefresh else { return }
        state = .reading
        start { await self.read(reader, $0) }
    }

    /// Asks the library again, without reading the card.
    public func checkLibrary() {
        guard snapshot != nil, canRefresh else { return }
        start { await self.checkLibrary($0) }
    }

    private func start(_ body: @escaping @MainActor (Int) async -> Void) {
        step += 1
        let current = step
        work?.cancel()
        work = Task { await body(current) }
    }

    private func read(_ reader: any CardListReader, _ current: Int) async {
        do {
            let found = try await reader.readList()
            guard current == step else { return }
            snapshot = found.snapshot
            let time = now()
            show(found.snapshot.entries.map { CardRecording($0, now: time) })
            if found.isComplete {
                picked.formIntersection(recordings.map(\.id))
                state = .complete
            } else {
                state = .failed(CardListProblem(found.failure))
            }
        } catch {
            guard current == step else { return }
            snapshot = nil
            show([])
            library = .unknown
            state = .failed(CardListProblem(error as? ListingFailure ?? .transportFailure))
            return
        }
        await checkLibrary(current)
    }

    private func checkLibrary(_ current: Int) async {
        guard let card = snapshot?.session.identity else { return }
        // KoeKit does not accept a larger recording as a target.
        let entries = recordings.filter { !$0.isTooLarge }.map(\.entry)
        guard !entries.isEmpty else { library = .known; return }
        library = .checking
        show(recordings, copies: [:])
        do {
            guard let copies else { throw LibraryProblem.noAccess }
            let found = try await copies.copies(of: entries, from: card)
            guard current == step else { return }
            show(recordings, copies: found)
            library = .known
            // While the list is incomplete nothing can be picked, and nothing is forgotten.
            if state == .complete { picked = Set(recordings.filter { canPick($0) }.map(\.id)).intersection(picked) }
        } catch {
            guard current == step else { return }
            library = .failed(error as? LibraryProblem ?? .noAccess)
        }
    }

    private func show(_ found: [CardRecording]) {
        recordings = found.sorted { left, right in
            if left.entry.recordedTime != right.entry.recordedTime { return left.entry.recordedTime > right.entry.recordedTime }
            return left.entry.originalName < right.entry.originalName
        }
        sections = CardSection.sections(of: recordings, now: now())
    }

    private func show(_ listed: [CardRecording], copies: [RecordingEntry: CardCopy]) {
        show(listed.map { recording -> CardRecording in
            var recording = recording
            recording.copy = copies[recording.entry]
            return recording
        })
    }

    // MARK: Selecting

    var canSelect: Bool { state == .complete && library == .known && !isLocked }

    public func canPick(_ recording: CardRecording) -> Bool {
        guard canSelect, !recording.isTooLarge else { return false }
        switch recording.copy {
        case .notDownloaded, .interrupted, .fileMissing: return true
        case .inLibrary, .needsCheck, .unsettled, nil: return false
        }
    }

    public var selection: Set<CardRecording.ID> {
        get { canSelect ? picked : [] }
        set {
            guard canSelect else { return }
            picked = Set(recordings.filter { newValue.contains($0.id) && canPick($0) }.map(\.id))
        }
    }

    private var new: [CardRecording] { recordings.filter { $0.copy != .fileMissing && canPick($0) } }
    public var newCount: Int { new.count }
    /// Also counts those whose file on this Mac is missing.
    var availableCount: Int { recordings.filter(canPick).count }

    /// Adds every recording that was not downloaded to the selection. Returns what VoiceOver
    /// reads, because the focus stays where it was.
    @discardableResult public func selectAllNew() -> String {
        if canSelect { picked.formUnion(new.map(\.id)) }
        return selectionText
    }

    /// `nil` when nothing is selected, and whenever nothing can be selected.
    public var choice: CardChoice? {
        guard canSelect, let snapshot, !picked.isEmpty else { return nil }
        return CardChoice(snapshot: snapshot, entries: recordings.filter { picked.contains($0.id) }.map(\.entry))
    }

    /// Waits until the step started last has ended.
    func settle() async { await work?.value }
}
