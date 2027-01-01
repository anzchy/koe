public enum AppPage: Hashable, Sendable { case library, card }

/// What the app shows when it opens.
public struct AppStart: Equatable, Sendable {
    var page: AppPage
    var recordings: [Recording]
    var opensSettings: Bool
    var isDemo: Bool

    init(page: AppPage = .library, recordings: [Recording] = [], opensSettings: Bool = false, isDemo: Bool = false) {
        self.page = page
        self.recordings = recordings
        self.opensSettings = opensSettings
        self.isDemo = isDemo
    }

    public static let standard = AppStart()

    /// Demo mode exists in Debug builds only. A Release build has neither the
    /// argument nor the demo recordings and always starts normally.
    public static func from(arguments: [String]) -> AppStart {
        #if DEBUG
        if let demo = DemoContent.start(arguments: arguments) { return demo }
        #endif
        return .standard
    }
}
