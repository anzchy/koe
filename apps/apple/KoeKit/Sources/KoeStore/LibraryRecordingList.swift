import Foundation

/// Result of a metadata-only check, never proof of the audio content.
public enum RecordingFileState: String, Equatable, Sendable {
    /// The registered file exists with the registered size. Its content was not read.
    /// It may still have the temporary name from its own download as a second hard
    /// link; `LocalRepair` lists and removes that name.
    case present
    /// The library folder is available and the registered file is not in it.
    case missing
    /// Something is at the registered path, but its kind, size or an unexplained extra
    /// hard link means that it cannot be taken for the registered file.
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
        let listed = try withValidatedDatabase { try $0.recordingSummaries() }
        // Spelled-out types: older compilers give up on this as one expression.
        let keyed: [(order: String, value: LibraryRecordingSummary)] = listed.map { recording in
            (order: recording.recordedTime.filter(\.isNumber), value: recording)
        }
        let sorted = keyed.sorted { left, right in
            if left.order != right.order { return left.order > right.order }
            return left.value.id.rawValue.uuidString < right.value.id.rawValue.uuidString
        }
        return sorted.map(\.value)
    }
}
