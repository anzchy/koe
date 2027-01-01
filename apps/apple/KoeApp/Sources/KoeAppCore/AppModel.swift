import Observation

/// The state behind the main window. Views read it and call its methods.
@MainActor @Observable public final class AppModel {
    public var page: AppPage
    public let library: LibraryModel
    public let isDemo: Bool
    private var settingsRequested: Bool

    /// Opens nothing yet; the library is opened when its page first loads.
    public convenience init(arguments: [String], place: LibraryPlace) {
        self.init(.from(arguments: arguments), library: Self.library(arguments: arguments, place: place))
    }

    init(_ start: AppStart, library: any LibrarySource) {
        page = start.page
        self.library = LibraryModel(library)
        isDemo = start.isDemo
        settingsRequested = start.opensSettings
    }

    public func connectCard() { page = .card }
    public func showLibrary() { page = .library }

    /// True once, when the app was started to show its settings.
    public func takeSettingsRequest() -> Bool {
        defer { settingsRequested = false }
        return settingsRequested
    }

    /// Called once when quitting. The order matters: first end the download
    /// queue, then close the library it writes to. There is no queue yet.
    public func close() async {
        await library.close()
    }

    private static func library(arguments: [String], place: LibraryPlace) -> any LibrarySource {
        #if DEBUG
        if let demo = DemoContent.library(arguments: arguments) { return demo }
        #endif
        return LibraryAccess(place: place)
    }
}
