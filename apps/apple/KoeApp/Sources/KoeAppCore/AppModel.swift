import Observation

/// The state behind the main window. Views read it and call its methods.
@MainActor @Observable public final class AppModel {
    public var page: AppPage
    public var selection: Recording.ID?
    public let recordings: [Recording]
    public let isDemo: Bool
    private var settingsRequested: Bool

    public init(_ start: AppStart) {
        page = start.page
        recordings = start.recordings.sorted { $0.recordedAt > $1.recordedAt }
        isDemo = start.isDemo
        settingsRequested = start.opensSettings
    }

    public var libraryIsEmpty: Bool { recordings.isEmpty }
    public var selectedRecording: Recording? { recordings.first { $0.id == selection } }

    public func connectCard() { page = .card }
    public func showLibrary() { page = .library }

    /// True once, when the app was started to show its settings.
    public func takeSettingsRequest() -> Bool {
        defer { settingsRequested = false }
        return settingsRequested
    }
}
