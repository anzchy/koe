#if DEBUG
import Foundation

/// Invented recordings and states for looking at each page without a card or a
/// library. The README lists the pages. Anything after `--demo` stays in demo
/// mode, so a mistyped page cannot reach the user's own library.
enum DemoContent {
    static let marker = "koe-demo-content-synthetic-only"

    static let problems: [String: LibraryProblem] = [
        "missing": .missing, "incomplete": .incomplete, "replaced": .replaced, "damaged": .damaged, "in-use": .inUse, "no-access": .noAccess,
        "newer-app": .needsNewerApp, "unknown-place": .placeUnknown, "unfinished": .unfinishedCreation, "download-open": .downloadNotFinished
    ]

    static func start(arguments: [String]) -> AppStart? {
        guard let page = page(arguments) else { return nil }
        return AppStart(page: page == "connect" ? .card : .library, opensSettings: page == "settings", isDemo: true)
    }

    static func library(arguments: [String]) -> DemoLibrary? {
        guard let page = page(arguments) else { return nil }
        if DemoLists.name(arguments) == "unavailable" { return DemoLibrary(.problem(.inUse)) }
        if let problem = problems[page] { return DemoLibrary(.problem(problem)) }
        switch page {
        case "library", "playing", "paused", "file-missing", "undecodable": return DemoLibrary(.recordings(recordings))
        case "many": return DemoLibrary(.recordings((0..<1_000).map { recording($0, "模拟录音 \($0 + 1)", hoursAgo: $0 * 5, bytes: 2_400_000) }))
        case "loading": return DemoLibrary(.loading)
        default: return DemoLibrary(.recordings([])) // "empty", other pages, or a mistyped one
        }
    }

    /// The pages that open with a recording already selected.
    static func playback(arguments: [String]) -> DemoPlayback? {
        switch page(arguments) {
        case "playing": DemoPlayback(selection: id(1), position: 760, plays: true)
        case "paused": DemoPlayback(selection: id(1), position: 760)
        case "file-missing": DemoPlayback(selection: id(4))
        case "undecodable": DemoPlayback(selection: id(7))
        default: nil
        }
    }

    /// An invented path for the demo engine, which never opens it.
    static func file(of recording: Recording.ID) -> RevealTarget {
        .file(URL(filePath: "/\(marker)/" + (recording == id(7) ? DemoPlaybackEngine.undecodable : "playable")))
    }

    private static func id(_ number: Int) -> Recording.ID { "\(marker)-\(number)" }

    private static func page(_ arguments: [String]) -> String? {
        arguments.first { $0 == "--demo" || $0.hasPrefix("--demo=") }.map { String($0.dropFirst("--demo=".count)) }
    }

    private static var recordings: [Recording] {
        [
            recording(1, "产品周会", hoursAgo: 0, bytes: 9_100_000),
            recording(2, "客户访谈", hoursAgo: 24, bytes: 11_800_000),
            recording(3, nil, hoursAgo: 48, bytes: 2_400_000),
            recording(4, "文件缺失的录音", hoursAgo: 72, bytes: 5_200_000, file: .missing),
            recording(5, "待重验的录音", hoursAgo: 24 * 40, bytes: 3_300_000, file: .needsReview),
            recording(6, "一个特别长的标题，用来检查列表和详情在窄窗口里怎样换行或截断", hoursAgo: 24 * 400, bytes: 128_000),
            recording(7, "无法播放的录音", hoursAgo: 24 * 401, bytes: 640_000)
        ]
    }

    private static func recording(_ number: Int, _ title: String?, hoursAgo: Int, bytes: Int64, file: Recording.File = .present) -> Recording {
        Recording(id: id(number), title: title, recordedAt: CardTime.now().addingTimeInterval(TimeInterval(-hoursAgo * 3_600)),
                  seconds: nil, byteCount: bytes, file: file)
    }
}

/// Keeps title changes in memory and has no files.
actor DemoLibrary: LibrarySource {
    enum Content: Sendable { case recordings([Recording]), problem(LibraryProblem), loading }
    private var content: Content

    init(_ content: Content) { self.content = content }

    func recordings() async throws -> [Recording] {
        switch content {
        case .recordings(let recordings): return recordings
        case .problem(let problem): throw problem
        case .loading:
            while true { try await Task.sleep(for: .seconds(3_600)) }
        }
    }

    func setTitle(_ title: String?, for id: Recording.ID) {
        guard case .recordings(var recordings) = content, let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].title = title
        content = .recordings(recordings)
    }

    func revealTarget(for id: Recording.ID) -> RevealTarget? { nil }
    func folder() -> URL? { nil }
    func close() {}
}
#endif
