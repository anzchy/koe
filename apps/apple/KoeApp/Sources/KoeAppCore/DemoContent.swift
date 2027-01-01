#if DEBUG
import Foundation

/// Invented recordings for looking at each page without a card or a library.
/// Start with `--demo=empty`, `library`, `connect` or `settings`.
enum DemoContent {
    static let marker = "koe-demo-content-synthetic-only"

    static func start(arguments: [String]) -> AppStart? {
        guard let argument = arguments.first(where: { $0 == "--demo" || $0.hasPrefix("--demo=") }) else { return nil }
        switch argument.dropFirst("--demo=".count) {
        case "library": return AppStart(recordings: recordings, isDemo: true)
        case "connect": return AppStart(page: .card, isDemo: true)
        case "settings": return AppStart(opensSettings: true, isDemo: true)
        default: return AppStart(isDemo: true) // "empty", or a mistyped page
        }
    }

    private static let recordings = [
        recording(1, "产品周会", at: 1_798_018_200, seconds: 2_892, bytes: 9_100_000),
        recording(2, "客户访谈", at: 1_797_926_400, seconds: 3_753, bytes: 11_800_000),
        recording(3, nil, at: 1_797_840_300, seconds: 754, bytes: 2_400_000),
        recording(4, "一个特别长的标题，用来检查列表和详情在窄窗口里怎样换行或截断", at: 1_797_580_800, seconds: 40, bytes: 128_000)
    ]

    private static func recording(_ number: Int, _ title: String?, at time: TimeInterval, seconds: Int, bytes: Int64) -> Recording {
        Recording(id: "\(marker)-\(number)", title: title, recordedAt: Date(timeIntervalSince1970: time), seconds: seconds, byteCount: bytes)
    }
}
#endif
