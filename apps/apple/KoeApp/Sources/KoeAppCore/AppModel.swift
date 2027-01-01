import Observation

/// The state behind the main window. Views read it and call its methods.
@MainActor @Observable public final class AppModel {
    public var page: AppPage
    public let library: LibraryModel
    /// The app's only player.
    public let player: PlayerModel
    public let isDemo: Bool
    private var settingsRequested: Bool
    /// The same library, asked what was downloaded from a card.
    @ObservationIgnored private(set) var cardCopies: (any CardCopySource)?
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
            self.library.selection = first?.selection
            playsFirstSelection = first?.plays ?? false
            return
        }
        #endif
        let library = LibraryAccess(place: place)
        self.init(.from(arguments: arguments), library: library, controls: SystemMediaControls())
        cardCopies = library
    }

    convenience init(_ start: AppStart, library: any LibrarySource, engine: any PlaybackEngine = AudioFileEngine(),
                     controls: (any MediaControls)? = nil) {
        // The library names the file; the app never builds such a path itself.
        let player = PlayerModel(files: { try await library.revealTarget(for: $0) }, engine: engine, controls: controls)
        self.init(start, library: library, player: player)
    }

    private init(_ start: AppStart, library: any LibrarySource, player: PlayerModel) {
        page = start.page
        self.library = LibraryModel(library)
        self.player = player
        isDemo = start.isDemo
        settingsRequested = start.opensSettings
    }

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

    /// Called once when quitting. The order matters: first end the download
    /// queue, then close the library it writes to. There is no queue yet.
    public func close() async {
        player.close()
        await library.close()
    }
}
