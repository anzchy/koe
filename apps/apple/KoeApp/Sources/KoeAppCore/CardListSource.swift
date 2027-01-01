import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

/// One attempt to read the card's list.
struct CardListRead: Sendable {
    let snapshot: ListSnapshot
    /// KoeKit's own decision. Only such a list may be selected from.
    let isComplete: Bool
    let failure: ListingFailure?
}

protocol CardListReader: Sendable {
    func readList() async throws -> CardListRead
}

extension BluetoothCardAccess: CardListReader {
    func readList() async throws -> CardListRead {
        let result = try await refresh()
        return CardListRead(snapshot: result.snapshot, isComplete: result.isDownloadReady, failure: result.failure)
    }
}

/// Which recordings of one card are in the library already.
protocol CardCopySource: Sendable {
    /// Throws when the library cannot answer; that never means "not downloaded".
    func copies(of entries: [RecordingEntry], from card: IdentityEvidence) async throws -> [RecordingEntry: CardCopy]
}

// KoeKit finds the copies and the unsettled downloads, one indexed lookup for each
// entry. `revalidateCandidates` is not used here because it reads the whole audio of
// every copy; KoeKit does that for the chosen recordings before a download. The files
// are looked at once for all, by name and size only.
extension LibraryAccess: CardCopySource {
    func copies(of entries: [RecordingEntry], from card: IdentityEvidence) async throws -> [RecordingEntry: CardCopy] {
        try await use { library -> [RecordingEntry: CardCopy] in
            var matches: [(entry: RecordingEntry, match: LibraryCandidateSnapshot)] = []
            for entry in entries {
                let target = try LibraryCandidateTarget(source: card, entry: entry)
                matches.append((entry: entry, match: try await library.candidateSnapshot(for: target)))
            }
            let earlier = try await EarlierDownloads(library)
            // Read last, so that it includes every copy found above.
            var files: [RecordingID: RecordingFileState] = [:]
            if matches.contains(where: { !$0.match.candidates.isEmpty }) {
                for listed in try await library.recordings() { files[listed.id] = listed.fileState }
            }
            var copies: [RecordingEntry: CardCopy] = [:]
            for (entry, match) in matches {
                copies[entry] = CardCopy(match, files: files, continued: try await earlier.continued(entry, of: card, in: library))
            }
            return copies
        }
    }
}

private extension CardCopy {
    /// `continued` is an earlier download that KoeKit allows to start again.
    init(_ match: LibraryCandidateSnapshot, files: [RecordingID: RecordingFileState], continued: EarlierDownload?) {
        let states = match.candidates.map { files[$0.recordingID] ?? .pendingReview }
        if states.contains(.present) {
            self = .inLibrary // also if another attempt at it was never settled
        } else if match.hasUnsettledDownload, continued?.attempt == nil {
            self = .unsettled
        } else if states.isEmpty {
            self = continued.map { $0.isCancelled ? .notDownloaded : .interrupted } ?? .notDownloaded
        } else {
            self = states.contains(.pendingReview) ? .needsCheck : .fileMissing
        }
    }
}
