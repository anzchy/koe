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
        "completed", "partial", "cancelled", "not-started", "start-check-failed", "library-changed", "library-unavailable",
        "interrupted", "recovered"
    ]

    @MainActor static func show(_ arguments: [String], in downloads: DownloadModel) {
        let option = "--download="
        guard let name = arguments.first(where: { $0.hasPrefix(option) })?.dropFirst(option.count) else { return }
        switch name {
        case "interrupted":
            downloads.show(interrupted: [InterruptedDownload(id: UUID(), title: "6月1日 09:30 的录音", isSaved: false),
                                         InterruptedDownload(id: UUID(), title: "6月1日 14:05 的录音", isSaved: true)], recovered: 0)
        case "recovered": downloads.show(interrupted: [], recovered: 2)
        default: if let phase = phase(String(name)) { show(phase, name: String(name), in: downloads) }
        }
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
        let current = phase == .running(.recovering) || phase == .running(.preparing) ? nil : items[1].id
        switch phase {
        case .idle: break
        case .running(.recovering), .running(.preparing), .finished(.failed):
            for index in items.indices {
                if case .running = phase { items[index].result = .waiting } else { items[index].result = .cancelled }
                items[index].original = .notChecked
            }
        case .running(.confirming): items[1].result = .saved
        case .running, .stopping: items[1].result = .active
        case .paused(let problem):
            items[1].result = problem.demoResult
            items[1].original = problem.demoOriginal
            if problem == .originalAnomalous { items[0].original = .anomalous }
        case .finished(let ending):
            for index in 1..<5 {
                items[index].result = ending == .completed ? .saved : (ending == .partial && index == 1 ? .skipped : .cancelled)
                if ending == .completed { items[index].original = .present }
            }
        }
        downloads.show(phase, items: items, current: current, isCancelling: name == "cancelling")
        if phase == .running(.receiving) {
            downloads.progress.show(received: 2_900_000, of: items[1].byteCount, remaining: name == "receiving" ? .seconds(95) : nil)
        }
    }
}

private extension DownloadProblem {
    var demoResult: DownloadResult {
        switch self {
        case .cleanupUnfinished, .originalAbsent, .originalAnomalous, .originalUnknown: .saved
        case .notRegistered: .savedNotRegistered
        case .listChanged, .differentCard: .waiting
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
