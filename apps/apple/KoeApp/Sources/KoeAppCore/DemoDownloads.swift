#if DEBUG
import Foundation
import KoeProtocol

/// Each state of a download, without a card, a library or files:
/// `--demo=connect --download=NAME`, or `--demo=library --download=NAME` for the other page.
/// The README lists the names.
enum DemoDownloads {
    static let names = [
        "recovering", "preparing", "checking", "receiving", "no-time", "saving", "confirming", "cancelling", "stopping",
        "check-failed", "not-answered", "failed", "bad-content", "list-changed", "no-space", "not-writable", "storage",
        "not-published", "not-registered", "cleanup-unfinished", "cannot-retry", "other-card",
        "original-absent", "original-anomalous", "original-unknown",
        "wifi-approving", "wifi-switching", "wifi-requesting", "wifi-receiving", "wifi-closing", "wifi-confirming",
        "wifi-not-used", "wifi-stopped", "wifi-expired", "hotspot-lost", "not-the-card", "hotspot-open", "hotspot-not-closable", "wifi-unpublished",
        "use-bluetooth",
        "completed", "partial", "cancelled", "not-started", "start-check-failed", "library-changed", "library-unavailable",
        "interrupted", "recovered"
    ]

    @MainActor static func show(_ arguments: [String], in downloads: DownloadModel) {
        guard let name = name(arguments) else { return }
        switch name {
        case "interrupted":
            downloads.show(interrupted: [InterruptedDownload(id: UUID(), title: "6月1日 09:30 的录音", isSaved: false),
                                         InterruptedDownload(id: UUID(), title: "6月1日 14:05 的录音", isSaved: true)], recovered: 0)
        case "recovered": downloads.show(interrupted: [], recovered: 2)
        default: if let phase = phase(name) { show(phase, name: name, in: downloads) }
        }
    }

    /// For the demo card, whose stored values are locked meanwhile.
    static func isRunning(_ arguments: [String]) -> Bool {
        switch name(arguments).flatMap(phase) {
        case .running, .stopping: true
        default: false
        }
    }

    private static func name(_ arguments: [String]) -> String? {
        let option = "--download="
        return arguments.first { $0.hasPrefix(option) }.map { String($0.dropFirst(option.count)) }
    }

    private static func phase(_ name: String) -> DownloadPhase? {
        switch name {
        case "recovering": .running(.recovering)
        case "preparing": .running(.preparing)
        case "checking": .running(.checking)
        case "receiving", "no-time", "cancelling": .running(.receiving)
        case "saving": .running(.saving)
        case "confirming": .running(.confirming)
        case "stopping": .stopping
        case "check-failed": .paused(.checkFailed)
        case "not-answered": .paused(.notAnswered)
        case "failed": .paused(.interrupted)
        case "bad-content": .paused(.badContent)
        case "list-changed": .paused(.listChanged)
        case "other-card": .paused(.differentCard)
        case "no-space": .paused(.noSpace(8_000_000))
        case "not-writable": .paused(.notWritable)
        case "storage": .paused(.storage)
        case "not-published": .paused(.notPublished)
        case "not-registered": .paused(.notRegistered)
        case "cleanup-unfinished": .paused(.cleanupUnfinished)
        case "cannot-retry": .paused(.cannotRetry)
        case "original-absent": .paused(.originalAbsent)
        case "original-anomalous": .paused(.originalAnomalous)
        case "original-unknown": .paused(.originalUnknown)
        case "wifi-approving": .running(.approving)
        case "wifi-switching": .running(.switching)
        case "wifi-requesting": .running(.requesting)
        case "wifi-receiving": .running(.receiving)
        case "wifi-closing": .running(.closing)
        case "wifi-confirming": .running(.confirmingAll)
        case "wifi-not-used": .paused(.wifiNotUsed)
        case "wifi-stopped", "use-bluetooth": .paused(.wifiStopped)
        case "wifi-expired": .paused(.approvalExpired)
        case "hotspot-lost": .paused(.hotspotLost)
        case "not-the-card": .paused(.notTheCard)
        case "hotspot-open", "hotspot-not-closable": .paused(.hotspotNotClosed)
        case "wifi-unpublished": .paused(.unpublished)
        case "completed": .finished(.completed)
        case "partial": .finished(.partial)
        case "cancelled": .finished(.cancelled)
        case "not-started": .finished(.failed(.connectionLost))
        case "start-check-failed": .finished(.failed(.checkFailed))
        case "library-changed": .finished(.failed(.libraryChanged))
        case "library-unavailable": .finished(.failed(.libraryUnavailable))
        default: nil
        }
    }

    @MainActor private static func show(_ phase: DownloadPhase, name: String, in downloads: DownloadModel) {
        var items = (0..<5).map { number -> DownloadItem in
            DownloadItem(RecordingEntry(index: "\(number + 1)", originalName: "\(DemoContent.marker)-\(number)",
                                        recordedTime: "2026060\(number + 1)093000", byteCount: UInt64(number + 2) * 2_300_000))
        }
        items[0].result = .saved
        items[0].original = .present
        // Before the first recording has its turn there is no current one.
        let withoutCurrent: [DownloadPhase] = [.running(.recovering), .running(.preparing), .running(.approving), .running(.switching),
                                               .paused(.wifiNotUsed), .paused(.approvalExpired)]
        let current = withoutCurrent.contains(phase) ? nil : items[1].id
        switch phase {
        case .idle: break
        case .running(.recovering), .running(.preparing), .running(.approving), .running(.switching), .finished(.failed),
             .paused(.wifiNotUsed), .paused(.approvalExpired):
            for index in items.indices {
                if case .finished = phase { items[index].result = .cancelled } else { items[index].result = .waiting }
                items[index].original = .notChecked
            }
        case .running(.confirming): items[1].result = .saved
        case .running(.closing), .running(.confirmingAll):
            for index in items.indices {
                items[index].result = .saved
                items[index].original = .pending
            }
        case .running, .stopping: items[1].result = .active
        case .paused(let problem):
            items[1].result = problem.demoResult
            items[1].original = problem.demoOriginal
            if problem == .originalAnomalous { items[0].original = .anomalous }
            if problem == .hotspotNotClosed {
                items[0].original = .pending
                items[1].original = .pending
            }
        case .finished(let ending):
            for index in 1..<5 {
                items[index].result = ending == .completed ? .saved : (ending == .partial && index == 1 ? .skipped : .cancelled)
                if ending == .completed { items[index].original = .present }
            }
        }
        // Over Wi-Fi an original is looked at only after the transfer.
        if name == "wifi-requesting" || name == "wifi-receiving" { items[0].original = .pending }
        let isOverWiFi = name.hasPrefix("wifi-") || ["hotspot-lost", "not-the-card", "hotspot-open", "hotspot-not-closable", "use-bluetooth"].contains(name)
        downloads.show(phase, items: items, current: current, isCancelling: name == "cancelling", isOverWiFi: isOverWiFi,
                       canCloseHotspot: name == "hotspot-open")
        if name == "use-bluetooth" { downloads.perform(.useBluetooth) }
        if phase == .running(.receiving) {
            downloads.progress.show(received: 2_900_000, of: items[1].byteCount, remaining: name == "receiving" ? .seconds(95) : nil)
        }
    }
}

private extension DownloadProblem {
    var demoResult: DownloadResult {
        switch self {
        case .cleanupUnfinished, .originalAbsent, .originalAnomalous, .originalUnknown, .hotspotNotClosed: .saved
        case .unpublished: .unpublished
        case .notRegistered: .savedNotRegistered
        case .listChanged, .differentCard, .wifiNotUsed, .approvalExpired: .waiting
        default: .failed
        }
    }

    var demoOriginal: CardOriginal {
        switch self {
        case .originalAbsent: .absent
        case .originalAnomalous: .present
        case .originalUnknown: .unknown
        default: .notChecked
        }
    }
}
#endif
