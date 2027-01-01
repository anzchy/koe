import Foundation
import Observation

/// The state behind the library page. All reading and writing happens in the
/// source, away from the main thread; this type only keeps the results.
@MainActor @Observable public final class LibraryModel {
    public enum State: Equatable, Sendable { case loading, ready, failed(LibraryProblem) }

    public private(set) var state = State.loading { didSet { if case .failed = state { failures += 1 } } }
    /// Counts the failures, because the same one can come again.
    private var failures = 0
    public private(set) var groups: [RecordingGroup] = []
    /// Where to look while `state` is `failed`.
    public private(set) var folder: URL?
    public var selection: Recording.ID?
    /// The recording whose title is being edited.
    public var renaming: Recording?
    /// One sentence to show after an action had no result.
    public var notice: String?

    @ObservationIgnored private let source: any LibrarySource
    @ObservationIgnored private var recordings: [Recording] = []
    @ObservationIgnored private var latestRead = 0

    init(_ source: any LibrarySource) { self.source = source }

    /// `nil` while the number is not known, which is not the same as zero.
    public var count: Int? { state == .ready ? groups.reduce(0) { $0 + $1.recordings.count } : nil }
    public var selectedRecording: Recording? { recording(selection) }

    /// Read by VoiceOver when it appears. While a title is edited it waits: that the title was
    /// not saved is read first, and the two would cut each other off.
    public var announcement: Announcement? {
        guard renaming == nil, case .failed(let problem) = state else { return nil }
        return Announcement(text: problem.title, isImportant: true, number: failures)
    }

    public func recording(_ id: Recording.ID?) -> Recording? {
        for group in groups { if let found = group.recordings.first(where: { $0.id == id }) { return found } }
        return nil
    }

    /// Reads the library, opening it if needed. Also the retry after a problem.
    public func load() async {
        latestRead += 1
        let read = latestRead
        if state != .ready { state = .loading }
        do {
            let found = try await source.recordings()
            guard read == latestRead else { return } // a newer read decides
            show(found, .ready, folder: nil)
        } catch is CancellationError {
            // The window closed; its next appearance reads again.
        } catch {
            let place = await source.folder()
            guard read == latestRead else { return }
            show([], .failed(error as? LibraryProblem ?? .noAccess), folder: place)
        }
    }

    /// "Today" changes at midnight, also while the window stays open.
    public func dayChanged() { groups = RecordingGroup.groups(of: recordings, now: CardTime.now()) }

    /// An empty title restores the default one. `false` means it was not saved.
    public func rename(_ id: Recording.ID, to text: String) async -> Bool {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = typed.isEmpty ? nil : typed
        if let current = recordings.first(where: { $0.id == id }), current.title == title { return true }
        var saved = true
        do { try await source.setTitle(title, for: id) } catch { saved = false }
        await load() // shows the stored title, or why the library is unavailable
        // Saving can fail after the title was stored; what was read decides.
        return saved || recording(id).map { $0.title == title } ?? false
    }

    /// What to show in Finder. `nil` after a failure, which is then visible here.
    public func revealTarget(for id: Recording.ID) async -> RevealTarget? {
        do {
            let target = try await source.revealTarget(for: id)
            switch target {
            case .file: break
            case .folder: await load() // the file has gone since the last read
            case nil: notice = "没有可以显示的文件。"
            }
            return target
        } catch {
            await load()
            return nil
        }
    }

    func close() async { await source.close() }

    private func show(_ found: [Recording], _ state: State, folder: URL?) {
        recordings = found
        dayChanged()
        self.folder = folder
        self.state = state
    }
}
