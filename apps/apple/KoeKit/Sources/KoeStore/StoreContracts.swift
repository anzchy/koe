import Foundation

public protocol StoreIDDomain: Sendable {}
public struct StoreID<Domain: StoreIDDomain>: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.rawValue == rhs.rawValue }
    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }
}
public enum LibraryDomain: StoreIDDomain {}
public enum RecordingDomain: StoreIDDomain {}
public enum SourceDomain: StoreIDDomain {}
public enum CopyDomain: StoreIDDomain {}
public enum BatchDomain: StoreIDDomain {}
public enum ItemDomain: StoreIDDomain {}
public enum AttemptDomain: StoreIDDomain {}
public enum OperationDomain: StoreIDDomain {}
public typealias LibraryID = StoreID<LibraryDomain>
public typealias RecordingID = StoreID<RecordingDomain>
public typealias SourceID = StoreID<SourceDomain>
public typealias CopyID = StoreID<CopyDomain>
public typealias BatchID = StoreID<BatchDomain>
public typealias ItemID = StoreID<ItemDomain>
public typealias AttemptID = StoreID<AttemptDomain>
public typealias OperationID = StoreID<OperationDomain>

public enum StoreIssue: String, Error, Equatable, Codable, Sendable {
    case implementationPending, invalidRequest, rootMissing, rootIdentityMismatch
    case unsafeRelativePath, linkedObject, writerBusy, invalidCompleteFile
    case operationConflict, closed, notFound, unsupportedVersion, storageUnavailable
}
public enum StorePhase: String, Equatable, Codable, Sendable { case open, registration, query, close, migration }
// Diagnostics are a deliberately closed whitelist. User/source/file values and
// underlying OS/SQLite error strings have no place in this type.
public struct StoreDiagnostic: Codable, Equatable, Sendable {
    public let version: Int
    public let phase: StorePhase
    public let issue: StoreIssue
    public init(phase: StorePhase, issue: StoreIssue) { version = 1; self.phase = phase; self.issue = issue }
}
public struct ManagedRelativePath: Hashable, Codable, Sendable {
    public let value: String
    public init(_ value: String) throws {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !value.isEmpty, !value.contains("\\"), !parts.isEmpty,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw StoreIssue.unsafeRelativePath }
        self.value = value
    }
    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(value)
    }
}
// Expected location/identity reference, not proof that the filesystem was checked.
// Every real open/write must validate it; a layout URL is not a write capability.
public struct ManagedLibraryRoot: Equatable, Codable, Sendable {
    public let location: URL
    public let libraryID: LibraryID
    public init(location: URL, libraryID: LibraryID) throws {
        guard location.isFileURL, location.path.hasPrefix("/") else { throw StoreIssue.invalidRequest }
        self.location = location; self.libraryID = libraryID
    }
    private enum CodingKeys: String, CodingKey { case location, libraryID }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(location: values.decode(URL.self, forKey: .location), libraryID: values.decode(LibraryID.self, forKey: .libraryID))
    }
}
public enum LibraryOpenIntent: Sendable {
    case createNew(ManagedLibraryRoot)
    case openExisting(ManagedLibraryRoot)
}
public struct LibraryLayout: Sendable {
    public let root: ManagedLibraryRoot
    public init(root: ManagedLibraryRoot) { self.root = root }
    public var audioDirectory: URL { root.location.appendingPathComponent("audio", isDirectory: true) }
    public var databaseLocation: URL { root.location.appendingPathComponent("state/library.sqlite") }
    public var identityLocation: URL { root.location.appendingPathComponent("state/library-id.json") }
    public var lockLocation: URL { root.location.appendingPathComponent("state/writer.lock") }
}
public enum CopyHealth: String, Equatable, Codable, Sendable { case verified, missing, damaged, needsRevalidation, pendingReview }
// Declares the completed caller boundary; Store must revalidate the actual file.
public enum CompleteFileEvidence: String, Equatable, Codable, Sendable { case p1StrictOgg }
// Candidate metadata never supplies a permanent recording ID or uniqueness key.
public struct RecordingSource: Equatable, Codable, Sendable {
    public let id: SourceID
    public let verifiedSerial: String
    public let originalName: String
    public let recordedTime: String
    public let byteCount: UInt64
    public init(id: SourceID, verifiedSerial: String, originalName: String, recordedTime: String, byteCount: UInt64) {
        self.id = id; self.verifiedSerial = verifiedSerial; self.originalName = originalName
        self.recordedTime = recordedTime; self.byteCount = byteCount
    }
}
public struct LibraryCopy: Equatable, Codable, Sendable {
    public let id: CopyID
    public let relativePath: ManagedRelativePath
    public let byteCount: UInt64
    public let sha256: String
    public let evidence: CompleteFileEvidence
    public init(id: CopyID, relativePath: ManagedRelativePath, byteCount: UInt64, sha256: String, evidence: CompleteFileEvidence) {
        self.id = id; self.relativePath = relativePath; self.byteCount = byteCount; self.sha256 = sha256; self.evidence = evidence
    }
}
public struct CompleteCopyRegistration: Equatable, Codable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let recordingID: RecordingID
    public let source: RecordingSource
    public let copy: LibraryCopy
    public let title: String?
    public init(operationID: OperationID, attemptID: AttemptID, recordingID: RecordingID,
                source: RecordingSource, copy: LibraryCopy, title: String? = nil) {
        self.operationID = operationID; self.attemptID = attemptID; self.recordingID = recordingID
        self.source = source; self.copy = copy; self.title = title
    }
}
public struct RegisteredRecording: Equatable, Codable, Sendable {
    public let libraryID: LibraryID
    public let registration: CompleteCopyRegistration
    public init(libraryID: LibraryID, registration: CompleteCopyRegistration) { self.libraryID = libraryID; self.registration = registration }
}
public struct LibraryCandidate: Equatable, Codable, Sendable {
    public let recordingID: RecordingID
    public let source: RecordingSource
    public let copy: LibraryCopy
    public let health: CopyHealth
    public init(recordingID: RecordingID, source: RecordingSource, copy: LibraryCopy, health: CopyHealth) {
        self.recordingID = recordingID; self.source = source; self.copy = copy; self.health = health
    }
}
// C1 owns the serial registry; later tickets supply their own migration content.
// No connection, row, or SQL execution closure leaks into this descriptor.
// Registration records ordered declarations, not execution of future business
// DDL. It must never be interpreted as an applied schema upgrade or backup.
public struct LibraryMigrationRegistration: Equatable, Codable, Sendable {
    public let identifier: String
    public let owner: String
    public let sequence: UInt32
    public init(identifier: String, owner: String, sequence: UInt32) {
        self.identifier = identifier; self.owner = owner; self.sequence = sequence
    }
}
