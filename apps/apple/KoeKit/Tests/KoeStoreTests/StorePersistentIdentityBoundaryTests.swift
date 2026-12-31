#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

private enum IdentityBoundaryFixtureIssue: Error { case malformedMetadata }
private final class IdentityBoundaryHit: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func mark() { lock.lock(); value = true; lock.unlock() }
    func observed() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}
private func boundaryLegacyV1(_ fixture: C1Fixture) throws -> Data {
    let data = try Data(contentsOf: LibraryLayout(root: fixture.root).identityLocation)
    guard let identity = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let libraryID = identity["libraryID"] else { throw IdentityBoundaryFixtureIssue.malformedMetadata }
    var legacy: [String: Any] = ["version": 1, "libraryID": libraryID]
    for name in ["root", "state", "audio", "lock", "database"] {
        guard let object = identity[name] as? [String: Any], let device = object["device"], let inode = object["inode"] else {
            throw IdentityBoundaryFixtureIssue.malformedMetadata
        }
        legacy[name] = ["device": device, "inode": inode]
    }
    return try JSONSerialization.data(withJSONObject: legacy, options: .sortedKeys)
}
private func writeBoundaryIdentity(_ data: Data, fixture: C1Fixture) throws {
    let file = try FileHandle(forWritingTo: LibraryLayout(root: fixture.root).identityLocation)
    try file.truncate(atOffset: 0); try file.write(contentsOf: data); try file.synchronize(); try file.close()
}
private func seedBoundaryLibrary(_ fixture: C1Fixture) async throws {
    let library = try await KoeLibrary.open(.createNew(fixture.root))
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
    await library.close()
}

@Suite(.storeExecutor) struct StorePersistentIdentityBoundaryTests {
    @Test func nilVolumeCapabilityFailsBeforeCreatingAnyRoot() async throws {
        let fixture = try C1Fixture()
        let hooks = LibraryIdentityTestHooks(volumeUUID: { _ in nil })
        await #expect(throws: StoreIssue.storageUnavailable) {
            _ = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: hooks)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
    }

    @Test(arguments: ["not-a-volume-uuid", "00000000-0000-0000-0000-000000000000"])
    func malformedOrZeroVolumeUUIDCannotCreateAnIdentity(_ value: String) async throws {
        let fixture = try C1Fixture()
        let hooks = LibraryIdentityTestHooks(volumeUUID: { _ in value })
        await #expect(throws: StoreIssue.storageUnavailable) {
            _ = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: hooks)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
    }

    @Test func descriptorAttributeDecoderChecksLengthAndNonzeroPayload() throws {
        for bytes in [[], [UInt8](repeating: 0, count: 19), [UInt8](repeating: 0, count: 21), [UInt8](repeating: 0, count: 20)] {
            #expect(throws: StoreIssue.storageUnavailable) { _ = try LibraryVolumeIdentity.decodeAttributeBuffer(bytes) }
        }
        var zero = [UInt8](repeating: 0, count: 20), length: UInt32 = 20
        withUnsafeBytes(of: &length) { zero.replaceSubrange(0..<4, with: $0) }
        #expect(throws: StoreIssue.storageUnavailable) { _ = try LibraryVolumeIdentity.decodeAttributeBuffer(zero) }
        let expected = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
        var valid = zero
        let payload: [UInt8] = [0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff]
        valid.replaceSubrange(4..<20, with: payload)
        #expect(try LibraryVolumeIdentity.decodeAttributeBuffer(valid) == expected.uuidString.lowercased())
        valid[0] ^= 1
        #expect(throws: StoreIssue.storageUnavailable) { _ = try LibraryVolumeIdentity.decodeAttributeBuffer(valid) }
    }

    @Test(arguments: ["missingUUID", "invalidUUID", "futureVersion"])
    func missingOrInvalidV2AnchorAndFutureVersionRefuseWithoutRewrite(_ fault: String) async throws {
        let fixture = try C1Fixture()
        try await seedBoundaryLibrary(fixture)
        let location = LibraryLayout(root: fixture.root).identityLocation
        guard var identity = try JSONSerialization.jsonObject(with: Data(contentsOf: location)) as? [String: Any] else {
            throw IdentityBoundaryFixtureIssue.malformedMetadata
        }
        switch fault {
        case "missingUUID": identity.removeValue(forKey: "volumeUUID")
        case "invalidUUID": identity["volumeUUID"] = "invalid-persistent-uuid"
        case "futureVersion": identity["version"] = 3
        default: throw IdentityBoundaryFixtureIssue.malformedMetadata
        }
        let changed = try JSONSerialization.data(withJSONObject: identity, options: .sortedKeys)
        try writeBoundaryIdentity(changed, fixture: fixture)
        let database = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: location) == changed)
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == database)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test(arguments: [LibraryIdentityUpgradeStep.temporarySynced, .beforeReplacement])
    func preReplacementUpgradeFailurePreservesExactLegacyBytesAndRecords(_ point: LibraryIdentityUpgradeStep) async throws {
        let fixture = try C1Fixture()
        try await seedBoundaryLibrary(fixture)
        let legacy = try boundaryLegacyV1(fixture)
        try writeBoundaryIdentity(legacy, fixture: fixture)
        let database = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        let hit = IdentityBoundaryHit()
        let hooks = LibraryIdentityTestHooks(upgrade: { step in
            if step == point { hit.mark(); throw StoreIssue.storageUnavailable }
        })
        await #expect(throws: StoreIssue.storageUnavailable) {
            _ = try await KoeLibrary.open(.openExisting(fixture.root), identityTesting: hooks)
        }
        #expect(hit.observed())
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).identityLocation) == legacy)
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == database)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await reopened.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        await reopened.close()
    }

    @Test func postRenameUpgradeFailureIsValidV2UncertaintyNotRollbackOrFalseSuccess() async throws {
        let fixture = try C1Fixture()
        try await seedBoundaryLibrary(fixture)
        let legacy = try boundaryLegacyV1(fixture)
        try writeBoundaryIdentity(legacy, fixture: fixture)
        let database = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        let hit = IdentityBoundaryHit()
        let hooks = LibraryIdentityTestHooks(upgrade: { step in
            if step == .afterReplacement { hit.mark(); throw StoreIssue.storageUnavailable }
        })
        await #expect(throws: StoreIssue.storageUnavailable) {
            _ = try await KoeLibrary.open(.openExisting(fixture.root), identityTesting: hooks)
        }
        #expect(hit.observed())
        let data = try Data(contentsOf: LibraryLayout(root: fixture.root).identityLocation)
        let identity = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(identity["version"] as? Int == 2)
        #expect(identity["volumeUUID"] as? String != nil)
        #expect(data != legacy) // a coherent committed identity is not rolled back
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == database)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        // A later explicit open validates actual v2 rather than inventing a new
        // library or silently continuing after the failed upgrade attempt.
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        let record = try await reopened.recording(fixture.registration.recordingID)
        #expect(record?.libraryID == fixture.root.libraryID)
        #expect(record?.registration == fixture.registration)
        await reopened.close()
    }
}
#endif
