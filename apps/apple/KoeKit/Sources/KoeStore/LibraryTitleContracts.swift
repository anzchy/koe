import Foundation

// Field-only mutation contract. The implementation must preserve all stable IDs,
// source/copy/history rows and immutable operation request bytes. Nil changes only
// the optional title, not the logical recording or its associated data.
// KoeLibrary applies this field-only mutation in its existing actor/writer boundary.
public protocol LibraryTitleUpdating: Sendable {
    func setTitle(_ title: String?, for recordingID: RecordingID) async throws -> RegisteredRecording
}
