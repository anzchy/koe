import Foundation
import KoeProtocol

/// What happened to the local copy. Only `saved` and `alreadySaved` mean that the
/// recording is in the library.
public enum DownloadResult: Sendable, CaseIterable {
    case waiting, active
    /// Checked and registered.
    case saved
    /// A verified copy was there before, so nothing was requested from the card.
    case alreadySaved
    /// The complete file is on this Mac, but the library has not confirmed it.
    case savedNotRegistered
    /// Received completely over Wi-Fi, but not put into the library. It is kept as it is.
    case unpublished
    case failed, cancelled, skipped
}

/// What the card's own list said after the download. It never changes the result above
/// (ADR 0002).
public enum CardOriginal: Sendable, CaseIterable {
    case notChecked
    /// Saved over Wi-Fi. The card's list cannot be read before its hotspot is closed.
    case pending
    case present, absent
    /// Present after its download and missing later.
    case anomalous
    /// There was no complete list to look at.
    case unknown
}

/// One recording of the current batch.
public struct DownloadItem: Identifiable, Equatable, Sendable {
    let entry: RecordingEntry
    public let title: String
    public internal(set) var result = DownloadResult.waiting
    public internal(set) var original = CardOriginal.notChecked

    init(_ entry: RecordingEntry) {
        self.entry = entry
        title = CardRecording(entry, now: CardTime.now()).title
    }

    public var id: CardRecording.ID { entry.recordingID }
    public var byteCount: UInt64 { entry.byteCount }
    var isInLibrary: Bool { result == .saved || result == .alreadySaved }
}

public enum DownloadStep: Sendable, CaseIterable {
    /// Files of an earlier run are still being checked. Nothing is asked of the card.
    case recovering
    /// The choice is compared with the card and the library, once for the batch.
    case preparing
    /// The whole list is read again before a file is requested. No file data yet.
    case checking
    case receiving, saving
    /// The list is read again to see whether the original is still on the card.
    case confirming
    // Only over Wi-Fi.
    /// The whole list is read over Bluetooth, once for the batch.
    case approving
    /// The user is asked to switch the network. No file data yet.
    case switching
    /// A file is requested. Its original was checked with the whole batch.
    case requesting
    /// Nothing more is transferred; the card turns its hotspot off.
    case closing
    /// The list is read again over Bluetooth for all originals of the batch.
    case confirmingAll
}

public enum DownloadPhase: Equatable, Sendable {
    case idle
    case running(DownloadStep)
    /// Nothing more is requested until the user decides.
    case paused(DownloadProblem)
    case stopping
    case finished(DownloadEnding)

    /// Stopped by a problem. Every page marks it with a symbol, and VoiceOver must not be cut off.
    public var isProblem: Bool {
        switch self {
        case .paused, .finished(.failed): true
        case .idle, .running, .stopping, .finished: false
        }
    }
}

public enum DownloadEnding: Equatable, Sendable {
    case completed
    /// The user ended the batch after a problem, or left some recordings out.
    case partial
    case cancelled
    /// Ended before the first file was requested.
    case failed(DownloadProblem)
}

public enum DownloadAction: Sendable, CaseIterable {
    case retry, skip, end
    /// Registers the complete file again. Nothing is requested from the card.
    case register
    /// Tidies up on this Mac after a registered file. Nothing is requested from the card.
    case finishSaving
    /// Reads the card's list once more.
    case checkCard
    case showFolder
    /// Checks the list again, then asks to switch the network again.
    case useWiFi
    /// Asks whether the rest may be downloaded over Bluetooth.
    case useBluetooth
}

/// Why the batch does not go on.
public enum DownloadProblem: Equatable, Sendable {
    // Before or instead of a request.
    case connectionLost, libraryUnavailable, libraryChanged
    case listChanged, differentCard, checkFailed
    /// Nothing of the file arrived. It is not known whether the card was asked for it: the
    /// connection may have failed before the request.
    case notAnswered
    // While receiving.
    case interrupted, badContent
    // On this Mac. The number is what is missing, where it is known.
    case noSpace(Int64?), notWritable, storage
    /// A complete file was received and not put into the library.
    case notPublished
    case notRegistered
    /// The recording is in the library. KoeKit could not remove the temporary file or confirm
    /// the folder afterwards, and the card's list was not read yet.
    case cleanupUnfinished
    case cannotRetry
    // On the card, after a successful download.
    case originalAbsent, originalAnomalous, originalUnknown
    // Only over Wi-Fi. The hotspot was closed, or its closing was at least asked for.
    /// The user did not switch, or the switch could not begin.
    case wifiNotUsed
    /// The transfer ended before its time, and there are recordings left.
    case wifiStopped
    /// Too long between the check of the list and the hotspot. Not an interrupted transfer.
    case approvalExpired
    case hotspotLost
    /// The first reply did not follow the card's protocol.
    case notTheCard
    case hotspotNotClosed
    /// A complete file is kept, but was not put into the library.
    case unpublished

    static let all: [DownloadProblem] = [
        .connectionLost, .libraryUnavailable, .libraryChanged, .listChanged, .differentCard, .checkFailed, .notAnswered,
        .interrupted, .badContent, .noSpace(nil), .notWritable, .storage, .notPublished, .notRegistered, .cleanupUnfinished,
        .cannotRetry, .originalAbsent, .originalAnomalous, .originalUnknown,
        .wifiNotUsed, .wifiStopped, .approvalExpired, .hotspotLost, .notTheCard, .hotspotNotClosed, .unpublished
    ]

    /// The first one is the page's main button. `DownloadModel.actions` has those that work now.
    public var actions: [DownloadAction] {
        switch self {
        case .checkFailed, .notAnswered, .interrupted, .badContent, .storage, .notPublished: [.retry, .skip, .end]
        case .noSpace: [.retry, .showFolder, .skip, .end]
        case .notWritable: [.retry, .showFolder, .end]
        case .notRegistered: [.register, .end]
        case .cleanupUnfinished: [.finishSaving, .showFolder, .end]
        case .originalUnknown, .hotspotNotClosed: [.checkCard, .end]
        case .wifiNotUsed, .wifiStopped, .approvalExpired, .hotspotLost, .notTheCard: [.useWiFi, .useBluetooth, .end]
        case .unpublished: [.skip, .end]
        // The authorization is over, or later downloads must not go on.
        case .connectionLost, .libraryUnavailable, .libraryChanged, .listChanged, .differentCard, .cannotRetry,
             .originalAbsent, .originalAnomalous: [.end]
        }
    }
}

/// A download that an earlier run of the app did not finish.
public struct InterruptedDownload: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    /// The complete file is here and only its registration is missing.
    public let isSaved: Bool
}
