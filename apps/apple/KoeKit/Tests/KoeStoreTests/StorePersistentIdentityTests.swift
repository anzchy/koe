#if os(macOS)
import Foundation
import Darwin
import CryptoKit
import GRDB
import Testing
import KoeDownload
@testable import KoeStore

private enum PersistentIdentityFixtureIssue: Error {
    case stableVolumeCapabilityUnavailable, malformedSyntheticIdentity, fixtureIO
}
private struct PersistentIdentityObject: Equatable {
    let device: UInt64
    let inode: UInt64
}
private let persistentIdentityObjectPaths = ["", "state", "audio", "state/writer.lock", "state/library.sqlite"]
private let persistentIdentityObjectKeys = ["root", "state", "audio", "lock", "database"]

private func persistentObject(_ path: URL) throws -> PersistentIdentityObject {
    var value = stat()
    guard lstat(path.path, &value) == 0 else { throw PersistentIdentityFixtureIssue.fixtureIO }
    return .init(device: UInt64(truncatingIfNeeded: value.st_dev), inode: UInt64(value.st_ino))
}
private func persistentObjectSnapshot(_ fixture: C1Fixture) throws -> [PersistentIdentityObject] {
    try persistentIdentityObjectPaths.map { component in
        try persistentObject(component.isEmpty ? fixture.root.location : fixture.root.location.appendingPathComponent(component))
    }
}
private func persistentVolumeUUID(_ fixture: C1Fixture) throws -> UUID {
    let values = try fixture.sandbox.resourceValues(forKeys: [.volumeUUIDStringKey])
    guard let string = values.volumeUUIDString, let uuid = UUID(uuidString: string) else {
        // Capability/setup failure is NOT a behavior RED or a simulated reboot.
        throw PersistentIdentityFixtureIssue.stableVolumeCapabilityUnavailable
    }
    return uuid
}
private func syntheticIdentity(_ fixture: C1Fixture) throws -> [String: Any] {
    let data = try Data(contentsOf: LibraryLayout(root: fixture.root).identityLocation)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw PersistentIdentityFixtureIssue.malformedSyntheticIdentity
    }
    return object
}
private func writeSyntheticIdentity(_ value: [String: Any], fixture: C1Fixture) throws {
    let data = try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
    let path = LibraryLayout(root: fixture.root).identityLocation
    let fd = Darwin.open(path.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw PersistentIdentityFixtureIssue.fixtureIO }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    // Keep the metadata file's own inode too; mutate only its serialized data.
    try file.truncate(atOffset: 0); try file.write(contentsOf: data)
    try file.synchronize(); try file.close()
}
private func containsPersistentVolume(_ value: Any, uuid: UUID) -> Bool {
    if let string = value as? String { return UUID(uuidString: string) == uuid }
    if let values = value as? [String: Any] { return values.values.contains { containsPersistentVolume($0, uuid: uuid) } }
    if let values = value as? [Any] { return values.contains { containsPersistentVolume($0, uuid: uuid) } }
    return false
}
private func replacingPersistentVolume(_ value: Any, actual: UUID, wrong: UUID) -> Any {
    if let string = value as? String, UUID(uuidString: string) == actual { return wrong.uuidString }
    if let values = value as? [String: Any] { return values.mapValues { replacingPersistentVolume($0, actual: actual, wrong: wrong) } }
    if let values = value as? [Any] { return values.map { replacingPersistentVolume($0, actual: actual, wrong: wrong) } }
    return value
}
private func historicalMountNumber(_ current: UInt64) -> UInt64 { current ^ 0x0001_0000 }
private func driftHistoricalDevices(_ identity: [String: Any]) throws -> [String: Any] {
    var value = identity
    for key in persistentIdentityObjectKeys {
        guard var object = value[key] as? [String: Any], let device = object["device"] as? NSNumber else {
            throw PersistentIdentityFixtureIssue.malformedSyntheticIdentity
        }
        object["device"] = historicalMountNumber(device.uint64Value); value[key] = object
    }
    return value
}
private func legacyIdentityV1(_ identity: [String: Any]) throws -> [String: Any] {
    // Exact documented historical v1 shape, not a guessed v2 serialization API.
    guard let libraryID = identity["libraryID"] else { throw PersistentIdentityFixtureIssue.malformedSyntheticIdentity }
    var result: [String: Any] = ["version": 1, "libraryID": libraryID]
    for key in persistentIdentityObjectKeys {
        guard let object = identity[key] as? [String: Any],
              let device = object["device"] as? NSNumber, let inode = object["inode"] as? NSNumber else {
            throw PersistentIdentityFixtureIssue.malformedSyntheticIdentity
        }
        result[key] = ["device": device, "inode": inode]
    }
    return result
}
private func seedPersistentIdentityCopy(_ fixture: C1Fixture, library: KoeLibrary) async throws {
    try fixture.bytes.write(to: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value), options: .withoutOverwriting)
    _ = try await library.registerCompleteCopy(fixture.registration)
}
private func identityDownloadIntent(_ fixture: C1Fixture) -> DownloadRegistrationIntent {
    .init(libraryID: fixture.root.libraryID, operationID: OperationID(), attemptID: AttemptID(),
          batchID: BatchID(), itemID: ItemID(), recordingID: RecordingID(), source: fixture.registration.source,
          selection: .init(sessionGeneration: UUID(), selectionID: UUID(), independentCount: 1, observedCount: 1, matchingTargets: 1),
          mode: .ordinary, title: "synthetic-persistent-identity")
}
private func identityDownloadReceipt(_ fixture: C1Fixture, intent: DownloadRegistrationIntent) throws -> DownloadPublicationReceipt {
    let part = try ManagedRelativePath("audio/.partial-" + UUID().uuidString.lowercased())
    let location = fixture.root.location.appendingPathComponent(part.value)
    try fixture.bytes.write(to: location, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: location); try file.synchronize(); try file.close()
    let object = try persistentObject(location), id = CopyID(), original = fixture.registration.copy
    let copy = LibraryCopy(id: id, relativePath: try ManagedRelativePath("audio/" + id.rawValue.uuidString.lowercased() + ".ogg"),
                           byteCount: original.byteCount, sha256: original.sha256, evidence: .p1StrictOgg)
    return .init(intent: intent, part: part, proposedCopy: copy,
                 partObject: .init(device: object.device, inode: object.inode), disposition: .publishNew)
}
private func replacingReceiptObject(_ receipt: DownloadPublicationReceipt, device: UInt64, inode: UInt64? = nil) -> DownloadPublicationReceipt {
    .init(intent: receipt.intent, part: receipt.part, proposedCopy: receipt.proposedCopy,
          partObject: .init(device: device, inode: inode ?? receipt.partObject.inode), disposition: receipt.disposition)
}
private func canonicalReceiptBytes(_ receipt: DownloadPublicationReceipt) throws -> Data {
    // Same Foundation Codable + sortedKeys primitive as production c2Encode.
    // No copied custom frame, Ogg or receipt parser and no checksum forgery.
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(receipt)
}
private func persistHistoricalReceiptDevice(_ fixture: C1Fixture, library: KoeLibrary,
                                           receipt: DownloadPublicationReceipt) async throws {
    let operation = receipt.intent.operationID.rawValue.uuidString.lowercased()
    let original = try canonicalReceiptBytes(receipt)
    let stored = try await library.withValidatedDatabase { database in
        try database.validatedRead { db -> Data in
            guard let value = try Data.fetchOne(db, sql: "SELECT receipt_json FROM download_registration_handoffs WHERE operation_id=?", arguments: [operation]) else {
                throw StoreIssue.notFound
            }
            return value
        }
    }
    #expect(stored == original)
    let changed = replacingReceiptObject(receipt, device: historicalMountNumber(receipt.partObject.device))
    #expect(changed.intent == receipt.intent && changed.part == receipt.part && changed.proposedCopy == receipt.proposedCopy)
    #expect(changed.partObject.inode == receipt.partObject.inode && changed.disposition == receipt.disposition)
    #expect(changed.partObject.device != receipt.partObject.device)
    let data = try canonicalReceiptBytes(changed)
    #expect(try JSONDecoder().decode(DownloadPublicationReceipt.self, from: data) == changed)
    let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try await library.withValidatedDatabase { database in
        try database.validatedWrite { db in
            try db.execute(sql: "UPDATE download_registration_handoffs SET receipt_json=?,receipt_checksum=? WHERE operation_id=?", arguments: [data,checksum,operation])
        }
    }
}

private func rewriteSyntheticDurableReceipt(_ receipt: DownloadPublicationReceipt, library: KoeLibrary) async throws {
    let data = try canonicalReceiptBytes(receipt)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let operation = receipt.intent.operationID.rawValue.uuidString.lowercased()
    try await library.withValidatedDatabase { database in
        try database.validatedWrite { db in
            try db.execute(sql: "UPDATE download_registration_handoffs SET receipt_json=?,receipt_checksum=? WHERE operation_id=?", arguments: [data,digest,operation])
        }
    }
}
private func rewriteSyntheticAudio(_ bytes: Data, at location: URL) throws {
    let fd = Darwin.open(location.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw PersistentIdentityFixtureIssue.fixtureIO }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.truncate(atOffset: 0); try file.write(contentsOf: bytes)
    try file.synchronize(); try file.close()
}

@Suite(.storeExecutor) struct StorePersistentIdentityTests {
    @Test func publishedReceiptHistoricalMountNumberDriftStillReconcilesStrictlyAndIdempotently() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library), intent = identityDownloadIntent(fixture)
        try await handoff.persistIntent(intent)
        let receipt = try identityDownloadReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        let part = fixture.root.location.appendingPathComponent(receipt.part.value)
        let target = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        try FileManager.default.linkItem(at: part, to: target)
        let originalObject = try persistentObject(target)
        await library.close()
        // Controlled historical DTO drift only, no actual remount or stat shim.
        let editing = try await KoeLibrary.open(.openExisting(fixture.root))
        try await persistHistoricalReceiptDevice(fixture, library: editing, receipt: receipt)
        #expect(try await DownloadRegistrationHandoff(library: editing).resolution(for: intent.operationID)?.state == .receiptDurable)
        await editing.close()
        #expect(try persistentObject(target) == originalObject)
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        let recovered = DownloadRegistrationHandoff(library: reopened)
        let first = try await recovered.reconcile(), second = try await recovered.reconcile()
        #expect(first.first?.state == .registered && first.first?.recovered == true)
        #expect(second.first?.state == .registered)
        #expect(first.first?.registered == second.first?.registered)
        #expect(try await reopened.registration(for: intent.operationID)?.registration.copy == receipt.proposedCopy)
        let counts = try await reopened.withValidatedDatabase { database in
            try database.validatedRead { db in
                [try Int.fetchOne(db, sql: "SELECT count(*) FROM logical_recordings") ?? -1,
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM local_copies") ?? -1,
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM registration_operations") ?? -1]
            }
        }
        #expect(counts == [1,1,1])
        await reopened.close()
        #expect(try Data(contentsOf: part) == fixture.bytes && Data(contentsOf: target) == fixture.bytes)
    }

    @Test func newStableIdentityReopensWhenOnlyAdvisoryHistoricalMountNumbersChange() async throws {
        let fixture = try C1Fixture(), uuid = try persistentVolumeUUID(fixture)
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        try await seedPersistentIdentityCopy(fixture, library: library); await library.close()
        let identity = try syntheticIdentity(fixture), anchored = containsPersistentVolume(identity, uuid: uuid)
        #expect(anchored, "New durable identity must contain a real persistent volume anchor")
        // Never turn a drifted, unanchored legacy-v1 record into a success case.
        guard anchored else { return }
        let before = try persistentObjectSnapshot(fixture)
        try writeSyntheticIdentity(driftHistoricalDevices(identity), fixture: fixture)
        #expect(try persistentObjectSnapshot(fixture) == before)
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await reopened.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        await reopened.close()
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func mismatchedPersistentVolumeAnchorRefusesOpenWithoutChangingDatabase() async throws {
        let fixture = try C1Fixture(), uuid = try persistentVolumeUUID(fixture)
        let library = try await KoeLibrary.open(.createNew(fixture.root)); await library.close()
        let identity = try syntheticIdentity(fixture), anchored = containsPersistentVolume(identity, uuid: uuid)
        #expect(anchored, "Volume-mismatch control requires a genuinely persisted stable anchor")
        guard anchored else { return }
        var wrong = UUID(); while wrong == uuid { wrong = UUID() }
        guard let changed = replacingPersistentVolume(identity, actual: uuid, wrong: wrong) as? [String: Any] else {
            throw PersistentIdentityFixtureIssue.malformedSyntheticIdentity
        }
        try writeSyntheticIdentity(changed, fixture: fixture)
        let before = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == before)
    }

    @Test func legacyV1WithStillValidLiveObjectProofKeepsRecordsOnOpen() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await seedPersistentIdentityCopy(fixture, library: library); await library.close()
        try writeSyntheticIdentity(legacyIdentityV1(syntheticIdentity(fixture)), fixture: fixture)
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await reopened.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        await reopened.close()
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func invalidSQLiteHeaderCannotTriggerLegacyIdentityUpgrade() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await seedPersistentIdentityCopy(fixture, library: library); await library.close()
        try writeSyntheticIdentity(legacyIdentityV1(syntheticIdentity(fixture)), fixture: fixture)
        let layout = LibraryLayout(root: fixture.root)
        let identity = try Data(contentsOf: layout.identityLocation)
        // Closed, isolated synthetic fixture only: deliberately corrupt its SQL
        // header through a test connection, not a second production queue.
        let fault = try DatabaseQueue(path: layout.databaseLocation.path)
        try await fault.write { db in
            try db.execute(sql: "UPDATE library_header SET library_id=? WHERE singleton=1", arguments: [UUID().uuidString.lowercased()])
        }
        try fault.close()
        let corrupted = try Data(contentsOf: layout.databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: layout.identityLocation) == identity)
        #expect(try Data(contentsOf: layout.databaseLocation) == corrupted)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func unanchoredLegacyV1HistoricalDeviceDriftFailsClosedAndPreservesAllBytes() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await seedPersistentIdentityCopy(fixture, library: library); await library.close()
        let legacy = try legacyIdentityV1(syntheticIdentity(fixture)), objects = try persistentObjectSnapshot(fixture)
        try writeSyntheticIdentity(driftHistoricalDevices(legacy), fixture: fixture)
        let identityLocation = LibraryLayout(root: fixture.root).identityLocation
        let identity = try Data(contentsOf: identityLocation), database = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: identityLocation) == identity)
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == database)
        #expect(try persistentObjectSnapshot(fixture) == objects)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test(arguments: persistentIdentityObjectKeys)
    func differentPersistentObjectInodeNeverAutoOpens(_ key: String) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root)); await library.close()
        var identity = try syntheticIdentity(fixture)
        guard var object = identity[key] as? [String: Any], let inode = object["inode"] as? NSNumber else {
            throw PersistentIdentityFixtureIssue.malformedSyntheticIdentity
        }
        object["inode"] = inode.uint64Value ^ 1; identity[key] = object
        try writeSyntheticIdentity(identity, fixture: fixture)
        let before = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == before)
    }

    @Test func wrongLibraryIDAndRealSameVolumeRootCloneCannotAutoOpen() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        try await seedPersistentIdentityCopy(fixture, library: library); await library.close()
        let wrong = try ManagedLibraryRoot(location: fixture.root.location, libraryID: LibraryID())
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(wrong)) }
        let originalObject = try persistentObject(fixture.root.location)
        let preserved = fixture.sandbox.appendingPathComponent("preserved-original-library")
        try FileManager.default.moveItem(at: fixture.root.location, to: preserved)
        try FileManager.default.copyItem(at: preserved, to: fixture.root.location)
        #expect(try persistentObject(fixture.root.location).inode != originalObject.inode)
        let before = try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation)
        await #expect(throws: StoreIssue.rootIdentityMismatch) { _ = try await KoeLibrary.open(.openExisting(fixture.root)) }
        #expect(try Data(contentsOf: LibraryLayout(root: fixture.root).databaseLocation) == before)
        #expect(try Data(contentsOf: preserved.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)) == fixture.bytes)
    }

    @Test func wrongCurrentDeviceAtNewReceiptWriteStillRejectsWithoutGrantingAuthority() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library), intent = identityDownloadIntent(fixture)
        try await handoff.persistIntent(intent)
        let receipt = try identityDownloadReceipt(fixture, intent: intent)
        let wrong = replacingReceiptObject(receipt, device: historicalMountNumber(receipt.partObject.device))
        await #expect(throws: StoreIssue.invalidCompleteFile) { try await handoff.persistValidatedReceipt(wrong) }
        #expect(try await handoff.resolution(for: intent.operationID)?.state == .intended)
        #expect(try await library.registration(for: intent.operationID) == nil)
        #expect(try Data(contentsOf: fixture.root.location.appendingPathComponent(receipt.part.value)) == fixture.bytes)
        await library.close()
    }

    @Test(arguments: ["validOggWrongDigest", "invalidOggMatchingReceiptDigest"])
    func publishedSameInodeMustStillPassIndependentOggAndDigestChecks(_ fault: String) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library), intent = identityDownloadIntent(fixture)
        try await handoff.persistIntent(intent)
        let receipt = try identityDownloadReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        let part = fixture.root.location.appendingPathComponent(receipt.part.value)
        let target = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        try FileManager.default.linkItem(at: part, to: target)
        let original = try persistentObject(target)
        var changed = Array(fixture.bytes)
        if fault == "validOggWrongDigest" {
            changed[changed.count - 1] ^= 1
            for index in 22..<26 { changed[index] = 0 }
            let checksum = DownloadOgg.pageChecksum(changed)
            for index in 0..<4 { changed[22+index] = UInt8(truncatingIfNeeded: checksum >> (index*8)) }
            try DownloadOgg.validate(Data(changed))
        } else {
            changed[0] = 0 // invalid Ogg, while the fixture's new SHA is exact
        }
        let bytes = Data(changed)
        try rewriteSyntheticAudio(bytes, at: part)
        #expect(try persistentObject(target) == original)
        if fault == "invalidOggMatchingReceiptDigest" {
            let old = receipt.proposedCopy
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let copy = LibraryCopy(id: old.id, relativePath: old.relativePath, byteCount: old.byteCount,
                                   sha256: digest, evidence: old.evidence)
            let matchingDigest = DownloadPublicationReceipt(intent: receipt.intent, part: receipt.part,
                proposedCopy: copy, partObject: receipt.partObject, disposition: receipt.disposition)
            try await rewriteSyntheticDurableReceipt(matchingDigest, library: library)
        }
        #expect(try await handoff.resolution(for: intent.operationID)?.state == .receiptDurable)
        #expect(try await handoff.reconcile().first?.state == .pendingReview)
        #expect(try await library.registration(for: intent.operationID) == nil)
        #expect(try Data(contentsOf: part) == bytes && Data(contentsOf: target) == bytes)
        await library.close()
    }

    @Test(arguments: ["sameBytesDifferentInode", "unexpectedThirdLink", "targetSymlink"])
    func strictPublishedReceiptGuardsStillPreserveUntrustedObjects(_ fault: String) async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library), intent = identityDownloadIntent(fixture)
        try await handoff.persistIntent(intent)
        let receipt = try identityDownloadReceipt(fixture, intent: intent)
        try await handoff.persistValidatedReceipt(receipt)
        let part = fixture.root.location.appendingPathComponent(receipt.part.value)
        let target = fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)
        switch fault {
        case "sameBytesDifferentInode":
            try FileManager.default.copyItem(at: part, to: target)
            #expect(try persistentObject(part).inode != persistentObject(target).inode)
        case "unexpectedThirdLink":
            try FileManager.default.linkItem(at: part, to: target)
            try FileManager.default.linkItem(at: part, to: fixture.root.location.appendingPathComponent("audio/synthetic-third-link.ogg"))
        case "targetSymlink":
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: fixture.input)
        default: throw StoreIssue.invalidRequest
        }
        #expect(try await handoff.reconcile().first?.state == .pendingReview)
        #expect(try await handoff.reconcile().first?.state == .pendingReview)
        #expect(try await library.registration(for: intent.operationID) == nil)
        #expect(try Data(contentsOf: part) == fixture.bytes && Data(contentsOf: target) == fixture.bytes)
        await library.close()
    }
}
#endif
