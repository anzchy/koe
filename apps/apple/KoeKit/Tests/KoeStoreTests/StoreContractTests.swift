import Foundation
import Testing
import KoeStore

@Suite(.storeExecutor) struct KoeStoreContractTests {
    @Test func stableIDsRoundTripAndMetadataDoesNotAllocateAnIdentity() throws {
        let id = RecordingID(), operation = OperationID(), attempt = AttemptID()
        let source = RecordingSource(id: SourceID(), verifiedSerial: "SYNTHETIC-C1-ALPHA", originalName: "synthetic-entry",
            recordedTime: "20260101000000", byteCount: 49)
        let copy = LibraryCopy(id: CopyID(), relativePath: try ManagedRelativePath("audio/synthetic.ogg"), byteCount: 49,
            sha256: String(repeating: "a", count: 64), evidence: .p1StrictOgg)
        let registration = CompleteCopyRegistration(operationID: operation, attemptID: attempt, recordingID: id, source: source, copy: copy)
        let decoded = try JSONDecoder().decode(CompleteCopyRegistration.self, from: JSONEncoder().encode(registration))
        let stable = decoded == registration
        #expect(stable)
        #expect(RecordingID() != id)
        #expect(decoded.operationID == operation && decoded.attemptID == attempt)
        // No metadata/digest-derived ID constructor or permanent uniqueness claim.
        #expect(LibraryLayout(root: try ManagedLibraryRoot(location: URL(fileURLWithPath: "/synthetic/c1"), libraryID: LibraryID())).audioDirectory.lastPathComponent == "audio")
    }
    @Test(arguments: ["../escape", "/absolute", "audio/../escape", "audio//file", "audio/./file", "audio\\file", "audio/\u{0}file"])
    func unsafeRelativePathsAreRejectedIncludingDecoding(_ value: String) throws {
        #expect(throws: StoreIssue.unsafeRelativePath) { try ManagedRelativePath(value) }
        let data = try JSONEncoder().encode(value)
        #expect(throws: StoreIssue.unsafeRelativePath) { try JSONDecoder().decode(ManagedRelativePath.self, from: data) }
    }
    @Test func diagnosticsHaveOnlyVersionPhaseAndControlledIssue() throws {
        let diagnostic = StoreDiagnostic(phase: .open, issue: .rootIdentityMismatch)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(diagnostic)) as? [String: Any])
        let keys = Set(json.keys)
        #expect(keys == ["version", "phase", "issue"])
    }
}
