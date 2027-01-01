import Darwin
import Foundation
import KoeStore

public enum RevealTarget: Equatable, Sendable {
    case file(URL)
    /// The file is missing; this is the folder it belongs in.
    case folder(URL)
}

/// What the library page needs. The app uses `LibraryAccess`; demo mode and
/// tests answer without files.
protocol LibrarySource: Sendable {
    func recordings() async throws -> [Recording]
    func setTitle(_ title: String?, for id: Recording.ID) async throws
    func revealTarget(for id: Recording.ID) async throws -> RevealTarget?
    /// The folder a person should look at when the library cannot be opened.
    func folder() async -> URL?
    func close() async
}

/// The app's only owner of the open library. Making one touches no file; the
/// library is opened at the first use and then shared.
///
/// Library-level failures are thrown as `LibraryProblem` and close the library,
/// so the next use opens the same library again from the start.
public actor LibraryAccess: LibrarySource {
    private let place: LibraryPlace
    private var opened: KoeLibrary?
    private var opening: Task<KoeLibrary, any Error>?
    private var isClosed = false

    public init(place: LibraryPlace) { self.place = place }

    /// The shared open library, for downloading and playback. Callers must not close it.
    public func library() async throws -> KoeLibrary {
        guard !isClosed else { throw LibraryProblem.noAccess }
        if let opened { return opened }
        let task: Task<KoeLibrary, any Error>
        if let opening { task = opening } else {
            let place = place
            task = Task.detached { try await Self.open(place) }
            opening = task
        }
        do {
            let library = try await task.value
            if opening == task { opening = nil; opened = library }
            return library
        } catch {
            if opening == task { opening = nil }
            throw error
        }
    }

    public func recordings() async throws -> [Recording] {
        try await use { library in try await library.recordings().map { Recording($0) } }
    }

    public func setTitle(_ title: String?, for id: Recording.ID) async throws {
        try await use { library in _ = try await library.setTitle(title, for: Self.key(id)) }
    }

    /// `nil` when the recording is not in the library.
    public func revealTarget(for id: Recording.ID) async throws -> RevealTarget? {
        try await use { library in
            let key = try Self.key(id), root = await library.root
            guard let listed = try await library.recordings().first(where: { $0.id == key }),
                  let record = try await library.recording(key) else { return nil }
            if listed.fileState == .missing { return .folder(LibraryLayout(root: root).audioDirectory) }
            return .file(root.location.appending(path: record.registration.copy.relativePath.value))
        }
    }

    func folder() -> URL? {
        if let saved = try? place.record.read() { return saved.root.location }
        let exists = (try? Self.exists(place.directory)) ?? false
        return exists ? place.directory : place.recordFile.deletingLastPathComponent()
    }

    /// Ends all use of the library. Call it last when quitting: the download
    /// queue has to finish first, because it still writes to the library.
    public func close() async {
        isClosed = true
        let library = opened, task = opening
        opened = nil
        opening = nil
        await library?.close()
        if let task, let late = try? await task.value { await late.close() }
    }

    private func use<Value: Sendable>(_ body: @Sendable (KoeLibrary) async throws -> Value) async throws -> Value {
        let library = try await self.library()
        do {
            return try await body(library)
        } catch let issue as StoreIssue {
            // These concern one request; the library itself is fine.
            if [StoreIssue.notFound, .invalidRequest, .operationConflict].contains(issue) { throw issue }
            // Release it first: the check below needs the library for itself.
            if opened === library { opened = nil }
            await library.close()
            throw await Self.problem(issue, at: library.root)
        }
    }

    // MARK: Opening

    /// A new library is made only when no location was ever saved and nothing is
    /// at the chosen place. The location is saved first and confirmed last:
    ///
    /// - Stopped before the library was made: the next start makes it, with the
    ///   identity already saved.
    /// - Made, but not confirmed: the next start opens that library and confirms
    ///   it. Until then `open` fails, so no recording can have been added.
    /// - Stopped halfway: reported as `unfinishedCreation`; nothing is deleted.
    /// - Confirmed: only ever opened, never made again.
    private static func open(_ place: LibraryPlace) async throws -> KoeLibrary {
        let file = place.record
        let record: LibraryRecord
        if let saved = try file.read() {
            record = saved
        } else {
            guard try !exists(place.directory) else { throw LibraryProblem.placeUnknown }
            record = LibraryRecord(root: try ManagedLibraryRoot(location: place.directory, libraryID: LibraryID()), isCreated: false)
            try file.save(record, replacing: false)
        }
        if record.isCreated { return try await openExisting(record.root) }

        let library = try await finishCreation(record.root)
        do {
            try file.save(LibraryRecord(root: record.root, isCreated: true), replacing: true)
            return library
        } catch {
            await library.close()
            throw error
        }
    }

    private static func finishCreation(_ root: ManagedLibraryRoot) async throws -> KoeLibrary {
        if try exists(root.location) {
            do { return try await openExisting(root) }
            catch LibraryProblem.missing, LibraryProblem.replaced { throw LibraryProblem.unfinishedCreation }
        }
        do {
            try FileManager.default.createDirectory(at: root.location.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try await KoeLibrary.open(.createNew(root))
        } catch {
            throw LibraryProblem.noAccess
        }
    }

    private static func openExisting(_ root: ManagedLibraryRoot) async throws -> KoeLibrary {
        do { return try await KoeLibrary.open(.openExisting(root)) }
        catch { throw await problem(error, at: root) }
    }

    /// The library must be closed: a closer look takes it for a moment.
    private static func problem(_ error: any Error, at root: ManagedLibraryRoot) async -> LibraryProblem {
        switch error as? StoreIssue {
        case .rootMissing: return .missing
        case .rootIdentityMismatch, .linkedObject: return .replaced
        case .writerBusy: return .inUse
        case .unsupportedVersion: return .needsNewerApp
        case .closed: return .noAccess
        default: break
        }
        switch await LibraryRecovery.inspect(root).condition {
        case .missing: return .missing
        case .identityMismatch: return .replaced
        case .damaged: return .damaged
        case .futureVersion, .unrecognizedSchema: return .needsNewerApp
        case .inUse: return .inUse
        case .ready, .upgradeAvailable, .interruptedWrite, .unavailable: return .noAccess
        }
    }

    /// Only a definite "nothing there" counts as absent.
    private static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw LibraryProblem.noAccess }
        return false
    }

    private static func key(_ id: Recording.ID) throws -> RecordingID {
        guard let value = UUID(uuidString: id) else { throw StoreIssue.notFound }
        return RecordingID(value)
    }
}

private extension Recording {
    init(_ summary: LibraryRecordingSummary) {
        let file: File = switch summary.fileState {
        case .present: .present
        case .missing: .missing
        case .pendingReview: .needsReview
        }
        self.init(id: summary.id.rawValue.uuidString, title: summary.title, recordedAt: CardTime.date(summary.recordedTime),
                  seconds: nil, byteCount: Int64(clamping: summary.byteCount), file: file)
    }
}
