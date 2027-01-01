import Observation

/// The state behind the main window. Views read it and call its methods.
@MainActor @Observable public final class AppModel {
    public var page: AppPage
    public let library: LibraryModel
    /// The app's only player.
    public let player: PlayerModel
    /// The app's only download.
    public let downloads: DownloadModel
    public let isDemo: Bool
    private var settingsRequested: Bool
    /// The same library, asked what was downloaded from a card.
    @ObservationIgnored private(set) var cardCopies: (any CardCopySource)?
    /// Whether an earlier run was looked at since the library was opened.
    @ObservationIgnored private var hasRecovered = false
    /// Demo mode only: play as soon as the chosen recording is shown.
    private var playsFirstSelection = false

    /// Opens nothing yet; the library is opened when its page first loads.
    public convenience init(arguments: [String], place: LibraryPlace) {
        #if DEBUG
        if let demo = DemoContent.library(arguments: arguments) {
            let first = DemoContent.playback(arguments: arguments)
            let player = PlayerModel(files: { DemoContent.file(of: $0) }, engine: DemoPlaybackEngine(), controls: nil,
                                     positions: first.map { [$0.selection: $0.position] } ?? [:])
            self.init(.from(arguments: arguments), library: demo, player: player)
            cardCopies = demo
            DemoDownloads.show(arguments, in: self.downloads)
            self.library.selection = first?.selection
            playsFirstSelection = first?.plays ?? false
            return
        }
        #endif
        self.init(.from(arguments: arguments), place: place, controls: SystemMediaControls(), sleep: IdleSleepBlocker())
    }

    /// The library at `place` and the downloads into it. Tests replace what belongs to the system.
    convenience init(_ start: AppStart, place: LibraryPlace, controls: (any MediaControls)?, sleep: any IdleSleepBlocking,
                     storage: DownloadStorage = DownloadStorage(), wifi: WiFiRoute = WiFiRoute()) {
        let user = LibraryUser()
        let library = LibraryAccess(place: place, beforeClosing: { await user.stop() })
        let downloads = DownloadModel(library: library, sleep: sleep, storage: storage, wifi: wifi)
        user.downloads = downloads
        self.init(start, library: library, controls: controls, downloads: downloads)
        cardCopies = library
        user.app = self
    }

    convenience init(_ start: AppStart, library: any LibrarySource, engine: any PlaybackEngine = AudioFileEngine(),
                     controls: (any MediaControls)? = nil, downloads: DownloadModel? = nil) {
        // The library names the file; the app never builds such a path itself.
        let player = PlayerModel(files: { try await library.revealTarget(for: $0) }, engine: engine, controls: controls)
        self.init(start, library: library, player: player, downloads: downloads)
    }

    private init(_ start: AppStart, library: any LibrarySource, player: PlayerModel, downloads: DownloadModel? = nil) {
        page = start.page
        self.library = LibraryModel(library)
        self.player = player
        self.downloads = downloads ?? DownloadModel(library: nil)
        isDemo = start.isDemo
        settingsRequested = start.opensSettings
        self.downloads.onSaved = { [library = self.library] in await library.load() }
    }

    /// Opens and reads the library. Once it is open, looks for what an earlier run left
    /// behind; not again each time the window is opened.
    public func load() async {
        await library.load()
        guard library.state == .ready else { hasRecovered = false; return }
        guard !hasRecovered else { return }
        hasRecovered = true
        // A task of its own: closing the window ends the caller's.
        await Task { await downloads.recover() }.value
    }

    /// A failed library is closed. Whoever opens it again, the next `load` looks again.
    fileprivate func libraryFailed() { hasRecovered = false }

    public func connectCard() { page = .card }
    public func showLibrary() { page = .library }

    /// Called for every change of the selected recording, also of its title or file.
    public func selectionChanged() {
        player.show(library.selectedRecording)
        if playsFirstSelection, library.selectedRecording != nil {
            playsFirstSelection = false
            player.play()
        }
    }

    /// True once, when the app was started to show its settings.
    public func takeSettingsRequest() -> Bool {
        defer { settingsRequested = false }
        return settingsRequested
    }

    /// Called once when quitting. The order matters: first end the download, which settles
    /// its queue and closes the connection, then close the library it writes to.
    /// `false` if a queue could not be settled. The library is closed even then, and the
    /// system frees it when the app has quit; the next start checks what was left.
    @discardableResult public func close() async -> Bool {
        player.close()
        let isSettled = await downloads.close()
        await library.close()
        return isSettled
    }
}

/// Lets the library end the downloads, which are made after it.
@MainActor private final class LibraryUser {
    weak var downloads: DownloadModel?
    weak var app: AppModel?

    /// Called each time the library has failed, before it is closed.
    func stop() async -> Bool {
        app?.libraryFailed()
        return await downloads?.stop() ?? true
    }
}
