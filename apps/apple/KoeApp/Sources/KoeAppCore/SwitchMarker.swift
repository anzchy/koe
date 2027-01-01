import Darwin
import Foundation

/// Remembers that a switch was begun and not ended, also when the App is killed.
protocol SwitchMarker: Sendable {
    /// `nil` only when nothing is there. Anything that cannot be read counts as unfinished.
    func read() async -> OriginalKind?
    func save(_ kind: OriginalKind) async throws
    func clear() async throws
}

/// One small file in the App's own folder. It holds the kind of state before the switch,
/// and no network name, password, address or device.
actor SwitchMarkerFile: SwitchMarker {
    private struct Content: Codable {
        var version = 1
        let wifiBefore: OriginalKind
    }

    static var standard: SwitchMarkerFile {
        SwitchMarkerFile(url: URL.applicationSupportDirectory.appending(path: "koe/network-switch.json"))
    }

    private let url: URL

    init(url: URL) { self.url = url }

    func read() -> OriginalKind? {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return nil }
        guard let data = try? Data(contentsOf: url), let content = try? JSONDecoder().decode(Content.self, from: data),
              content.version == 1 else { return .unclear }
        return content.wifiBefore
    }

    /// Complete and on the disk, or an error.
    func save(_ kind: OriginalKind) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: part) } // already renamed on success
        try JSONEncoder().encode(Content(wifiBefore: kind)).write(to: part, options: .withoutOverwriting)
        try synchronize(part)
        guard rename(part.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try synchronize(folder)
    }

    func clear() throws {
        guard unlink(url.path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
    }

    private func synchronize(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

#if DEBUG
/// Forgets everything when the App ends. For tests and the demo mode.
actor MemorySwitchMarker: SwitchMarker {
    private struct Refused: Error {}
    private var kind: OriginalKind?
    private let failsSaving: Bool
    private var failsClearing: Bool
    private let beforeSaving: @Sendable () async -> Void

    init(_ kind: OriginalKind? = nil, failsSaving: Bool = false, failsClearing: Bool = false,
         beforeSaving: @escaping @Sendable () async -> Void = {}) {
        self.kind = kind
        self.failsSaving = failsSaving
        self.failsClearing = failsClearing
        self.beforeSaving = beforeSaving
    }

    func set(failsClearing: Bool) { self.failsClearing = failsClearing }

    func read() -> OriginalKind? { kind }
    func save(_ kind: OriginalKind) async throws {
        await beforeSaving()
        if failsSaving { throw Refused() }
        self.kind = kind
    }
    func clear() throws {
        if failsClearing { throw Refused() }
        kind = nil
    }
}
#endif
