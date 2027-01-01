import Foundation

/// Result of a metadata-only check, never proof of the audio content.
public enum RecordingFileState: String, Equatable, Sendable {
    /// The registered file exists with the registered size. Its content was not read.
    case present
    /// The library folder is available and the registered file is not in it.
    case missing
    /// Something is at the registered path, but it is not the plain file that was registered.
    case pendingReview
}

/// One registered recording. Everything except `fileState` is a database fact.
public struct LibraryRecordingSummary: Equatable, Identifiable, Sendable {
    public let id: RecordingID
    public let title: String?
    public let originalName: String
    /// As registered: `yyyyMMddHHmmss` or `yyyy-MM-dd HH:mm:ss`, in the card's local time.
    public let recordedTime: String
    public let byteCount: UInt64
    public let fileState: RecordingFileState
    public init(id: RecordingID, title: String?, originalName: String, recordedTime: String,
                byteCount: UInt64, fileState: RecordingFileState) {
        self.id = id; self.title = title; self.originalName = originalName
        self.recordedTime = recordedTime; self.byteCount = byteCount; self.fileState = fileState
    }
}

extension KoeLibrary {
    /// Registered recordings, newest first. Read-only: it changes no file or row,
    /// reads no audio and contacts no card. Unregistered downloads are not included.
    public func recordings() async throws -> [LibraryRecordingSummary] {
        try withValidatedDatabase { try $0.recordingSummaries() }
            .map { (order: $0.recordedTime.filter(\.isNumber), value: $0) }
            .sorted {
                $0.order != $1.order ? $0.order > $1.order
                    : $0.value.id.rawValue.uuidString < $1.value.id.rawValue.uuidString
            }
            .map { $0.value }
    }
}
