import Foundation
import GRDB

extension KoeLibrary: LibraryTitleUpdating {
    // The actor turn contains no suspension between the field-only transaction
    // and its readback. Immutable registration requests and asset rows stay intact.
    public func setTitle(_ title: String?, for recordingID: RecordingID) async throws -> RegisteredRecording {
        try withValidatedDatabase { database in
            try database.validatedWrite { db in
                let key = LibraryDatabase.key(recordingID)
                guard try String.fetchOne(db, sql: "SELECT recording_id FROM logical_recordings WHERE recording_id=?",
                                          arguments: [key]) != nil else { throw StoreIssue.notFound }
                try db.execute(sql: "UPDATE logical_recordings SET title=? WHERE recording_id=?", arguments: [title, key])
            }
            guard let record = try database.recording(recordingID) else { throw StoreIssue.notFound }
            return record
        }
    }
}
