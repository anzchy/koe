#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

// The library_header fields are read before the shared registration check, so
// they need the same guarantee: a wrong shape is refused, never a crash.
// C7HeaderChild supplies the bounded child process and both public entries.
enum C7LeadingFault: String, Sendable {
    case idBytes, idAsBlob, versionText, versionBytes, versionReal, noLibraryID, noVersion, noSingleton
    case valid, newerHeader, newerHeaderWithBadID, newerFormatWithBadID, foreignID, numericID, damagedPage
    func apply(to fixture: C5RetentionFixture) async throws {
        let statement: String
        switch self {
        case .valid: return
        case .damagedPage: try await fixture.damagePage(of: "library_header"); return
        // 0xFF never occurs in UTF-8, so no text conversion can accept it.
        case .idBytes: statement = "UPDATE library_header SET library_id=x'FF'"
        case .idAsBlob: statement = "UPDATE library_header SET library_id=CAST(library_id AS BLOB)"
        case .versionText: statement = "UPDATE library_header SET schema_version='synthetic'"
        case .versionBytes: statement = "UPDATE library_header SET schema_version=x'FF'"
        case .versionReal: statement = "UPDATE library_header SET schema_version=1.5"
        case .noLibraryID: statement = "ALTER TABLE library_header DROP COLUMN library_id"
        case .noVersion: statement = "ALTER TABLE library_header DROP COLUMN schema_version"
        case .noSingleton: statement = "ALTER TABLE library_header RENAME COLUMN singleton TO synthetic_singleton"
        case .newerHeader: statement = "UPDATE library_header SET schema_version=2"
        case .newerHeaderWithBadID: statement = "UPDATE library_header SET schema_version=2,library_id=x'FF'"
        case .newerFormatWithBadID: statement = "UPDATE library_header SET library_id=x'FF'; PRAGMA user_version=2"
        case .foreignID: statement = "UPDATE library_header SET library_id='\(UUID().uuidString.lowercased())'"
        case .numericID: statement = "UPDATE library_header SET library_id=42" // stored as text
        }
        try await c7EditIntact(fixture, statement)
    }
}
private let c7DistinctHeaders: [(C7LeadingFault, StoreIssue?, LibraryCondition)] = [
    (.valid, nil, .ready),
    (.newerHeader, .unsupportedVersion, .futureVersion),
    // open() refuses at the ID; the report must still say the library is newer.
    (.newerHeaderWithBadID, .storageUnavailable, .futureVersion),
    (.newerFormatWithBadID, .unsupportedVersion, .futureVersion),
    (.foreignID, .rootIdentityMismatch, .identityMismatch),
    (.numericID, .rootIdentityMismatch, .identityMismatch),
    (.damagedPage, .storageUnavailable, .damaged)]

@Suite(.serialized, .storeExecutor) struct C7LeadingHeaderRefusalTests {
    private func expect(_ fault: C7LeadingFault, open issue: StoreIssue?, inspect condition: LibraryCondition) async throws {
        let fixture = try await c7UpgradedLibrary()
        try await fault.apply(to: fixture)
        let before = try C7Untouched(fixture)
        let opened = try await C7HeaderChild.run(.open, fixture)
        #expect(opened.reachedEntry)
        #expect(opened.ending == .exited(issue == nil ? C7HeaderChild.opened : C7HeaderChild.refused))
        #expect(opened.reply == C7HeaderChild.Reply(issue: issue))
        let inspected = try await C7HeaderChild.run(.inspect, fixture)
        #expect(inspected.reachedEntry)
        #expect(inspected.ending == .exited(C7HeaderChild.inspected))
        #expect(inspected.reply == C7HeaderChild.Reply(condition: condition, writable: condition == .ready))
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }

    @Test(arguments: [C7LeadingFault.idBytes, .idAsBlob, .versionText, .versionBytes, .versionReal, .noLibraryID, .noVersion, .noSingleton])
    func malformedHeaderIsRefusedAsUnrecognized(fault: C7LeadingFault) async throws {
        try await expect(fault, open: .storageUnavailable, inspect: .unrecognizedSchema)
    }

    @Test(arguments: c7DistinctHeaders)
    func validNewerForeignAndDamagedHeadersStayDistinct(fault: C7LeadingFault, issue: StoreIssue?, condition: LibraryCondition) async throws {
        try await expect(fault, open: issue, inspect: condition)
    }

    // inspect() and restore() apply the same check to each backup.
    @Test func backupWithAMalformedHeaderIsNeitherOfferedNorRestored() async throws {
        let fixture = try await c7UpgradedLibrary()
        try await C7LeadingFault.versionText.apply(to: fixture)
        let captured = try c7CaptureCurrentState(fixture)
        try #require(captured.number == 2)
        try fixture.overwrite(0, Data(repeating: 0xA5, count: 4096))
        let before = try C7Untouched(fixture)
        let child = try await C7HeaderChild.run(.inspect, fixture)
        #expect(child.reachedEntry)
        // Only a child that survived makes the in-process calls below safe.
        try #require(child.ending == .exited(C7HeaderChild.inspected))
        #expect(child.reply == C7HeaderChild.Reply(condition: .damaged, writable: false))
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.verifiedBackups.map(\.number) == [1])
        let refused = await c7Issue { _ = try await LibraryRecovery.restore(fixture.root, backup: 2) }
        #expect(refused == .unsupportedVersion)
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }
}
#endif
