import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore
@testable import KoeAppCore

extension RecordingEntry {
    static func synthetic(_ name: String, time: String = "20260101080000", bytes: UInt64 = 1_000_000) -> RecordingEntry {
        RecordingEntry(index: "1", originalName: name, recordedTime: time, byteCount: bytes)
    }
}

/// A connected card whose lists and timing the test decides.
actor StubCard: CardListReader {
    private var answer: CardListRead
    private var failure: ListingFailure?
    private var holdsNext = false
    private var held: CheckedContinuation<Void, Never>?
    private(set) var reads = 0

    init(_ entries: [RecordingEntry]) { answer = Self.complete(entries) }

    func list(_ entries: [RecordingEntry]) { answer = Self.complete(entries); failure = nil }
    func stopAfter(_ entries: [RecordingEntry], _ failure: ListingFailure) {
        answer = CardListRead(snapshot: Self.snapshot(entries, entries.isEmpty ? .unknown : .partial), isComplete: false, failure: failure)
        self.failure = nil
    }
    func refuse(_ failure: ListingFailure) { self.failure = failure }
    func holdNextRead() { holdsNext = true }
    var isHolding: Bool { held != nil }
    func release() { held?.resume(); held = nil }

    func readList() async throws -> CardListRead {
        reads += 1
        let answer = answer, failure = failure
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { held = $0 }
        }
        if let failure { throw failure }
        return answer
    }

    private static func complete(_ entries: [RecordingEntry]) -> CardListRead {
        CardListRead(snapshot: snapshot(entries, .complete), isComplete: true, failure: nil)
    }
    private static func snapshot(_ entries: [RecordingEntry], _ completeness: ListCompleteness) -> ListSnapshot {
        let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-APP"),
                                     firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
        return ListSnapshot(session: session, independentCount: entries.count, entries: entries, coveredRanges: [], completeness: completeness)
    }
}

/// Library facts by original name. Everything else was not downloaded.
actor StubCopies: CardCopySource {
    private var known: [String: CardCopy]
    private var problem: LibraryProblem?
    private var holdsNext = false
    private var held: CheckedContinuation<Void, Never>?
    private(set) var asked: [String] = []

    init(_ known: [String: CardCopy] = [:], problem: LibraryProblem? = nil) { self.known = known; self.problem = problem }

    func answer(_ known: [String: CardCopy] = [:], problem: LibraryProblem? = nil) { self.known = known; self.problem = problem }
    func holdNextCheck() { holdsNext = true }
    var isHolding: Bool { held != nil }
    func release() { held?.resume(); held = nil }

    func copies(of entries: [RecordingEntry], from card: IdentityEvidence) async throws -> [RecordingEntry: CardCopy] {
        asked = entries.map(\.originalName)
        let known = known, problem = problem
        if holdsNext {
            holdsNext = false
            await withCheckedContinuation { held = $0 }
        }
        if let problem { throw problem }
        var found: [RecordingEntry: CardCopy] = [:]
        for entry in entries { found[entry] = known[entry.originalName] ?? .notDownloaded }
        return found
    }
}

@MainActor struct CardListFixture {
    nonisolated static let now = CardTime.date("20260601120000")!
    let card: StubCard
    let copies: StubCopies
    let list: CardListModel

    init(_ entries: [RecordingEntry], copies known: [String: CardCopy] = [:]) {
        card = StubCard(entries)
        copies = StubCopies(known)
        list = CardListModel(copies: copies, now: { Self.now })
    }

    /// Connects and reads, as the card page does.
    func open() async {
        list.begin(with: card)
        list.load()
        await list.settle()
    }

    func refresh() async { list.refresh(); await list.settle() }

    func recording(_ name: String) -> CardRecording? { list.recordings.first { $0.entry.originalName == name } }

    func pick(_ names: String...) { list.selection = Set(names.compactMap { recording($0)?.id }) }

    var picked: [String] { list.choice?.entries.map(\.originalName).sorted() ?? [] }
}

/// A finished transfer that was never registered, as after the app was stopped.
enum SyntheticDownload {
    static func leaveUnsettled(in library: KoeLibrary, name: String, time: String) async throws {
        let bytes = SyntheticRecording.bytes, root = await library.root, attempt = AttemptID(), copy = CopyID()
        let source = RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-APP", originalName: name,
                                     recordedTime: time, byteCount: UInt64(bytes.count))
        let selection = DownloadSelectionAttribution(sessionGeneration: UUID(), selectionID: UUID(),
                                                     independentCount: 1, observedCount: 1, matchingTargets: 1)
        let intent = DownloadRegistrationIntent(libraryID: root.libraryID, operationID: OperationID(), attemptID: attempt,
                                                batchID: BatchID(), itemID: ItemID(), recordingID: RecordingID(),
                                                source: source, selection: selection, mode: .ordinary)
        let part = try ManagedRelativePath("audio/.partial-app-" + attempt.rawValue.uuidString.lowercased())
        let target = try ManagedRelativePath("audio/" + copy.rawValue.uuidString.lowercased() + ".ogg")
        let file = root.location.appending(path: part.value)
        try bytes.write(to: file, options: .withoutOverwriting)
        let facts = try FileManager.default.attributesOfItem(atPath: file.path)
        let device = (facts[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (facts[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let proposed = LibraryCopy(id: copy, relativePath: target, byteCount: UInt64(bytes.count),
                                   sha256: SyntheticRecording.digest, evidence: .p1StrictOgg)
        let receipt = DownloadPublicationReceipt(intent: intent, part: part, proposedCopy: proposed,
                                                 partObject: DownloadFileObjectIdentity(device: device, inode: inode),
                                                 disposition: .publishNew)
        let handoff = DownloadRegistrationHandoff(library: library)
        try await handoff.persistIntent(intent)
        try await handoff.persistValidatedReceipt(receipt)
    }
}
