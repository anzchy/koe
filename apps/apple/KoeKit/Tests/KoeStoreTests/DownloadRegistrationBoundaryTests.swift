#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeStore
import KoeDownload
import KoeProtocol

// C1Fixture builds a fresh, isolated, non-playable synthetic Ogg and validates it
// with DownloadOgg. Reuse it, rather than copy any Ogg/hash/packet parser.
func c2Intent(_ fixture: C1Fixture, mode: DownloadRegistrationMode = .ordinary,
              matchingTargets: UInt32 = 1) -> DownloadRegistrationIntent {
    let value = fixture.registration
    return DownloadRegistrationIntent(libraryID: fixture.root.libraryID, operationID: value.operationID,
        attemptID: value.attemptID, batchID: BatchID(), itemID: ItemID(), recordingID: value.recordingID,
        source: value.source, selection: .init(sessionGeneration: UUID(), selectionID: UUID(),
            independentCount: 2, observedCount: 2, matchingTargets: matchingTargets), mode: mode, title: value.title)
}
func c2Issue(_ operation: () async throws -> Void) async -> StoreIssue? {
    do { try await operation(); return nil }
    catch { return error as? StoreIssue ?? .storageUnavailable }
}
func c2Receipt(_ fixture: C1Fixture, intent: DownloadRegistrationIntent,
               disposition: DownloadPublicationDisposition = .publishNew,
               object: DownloadFileObjectIdentity = .init(device: 0, inode: 0)) throws -> DownloadPublicationReceipt {
    // An explicit crash-state fixture, NOT a claim that P1 exposes its actual
    // pre-publication paths. The real DownloadQueue hook still needs root scope.
    DownloadPublicationReceipt(intent: intent,
        part: try ManagedRelativePath("audio/.partial-c2-" + intent.attemptID.rawValue.uuidString.lowercased()),
        proposedCopy: fixture.registration.copy,
        partObject: object, disposition: disposition)
}

@Suite(.storeExecutor) struct DownloadRegistrationBoundaryTests {
    @Test func durableIntentIsQueryableAfterClosingAndReopeningTheRealLibrary() async throws {
        let fixture = try C1Fixture()
        let owned = c2Intent(fixture)
        let library = try await KoeLibrary.open(.createNew(fixture.root))
        let handoff = DownloadRegistrationHandoff(library: library)
        let issue = await c2Issue { try await handoff.persistIntent(owned) }
        #expect(issue == nil) // expected behavior RED: explicit implementationPending
        await library.close()
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        do {
            let value = try await DownloadRegistrationHandoff(library: reopened).resolution(for: owned.operationID)
            #expect(value?.operationID == owned.operationID)
            #expect(value?.attemptID == owned.attemptID)
            #expect(value?.state == .intended)
        } catch { Issue.record("durable intent query unavailable") }
        await reopened.close()
    }

    @Test func receiptStoresExactPathsAttributionAndDispositionBeforeAnyPublication() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        let draft = try c2Receipt(fixture, intent: intent)
        let part = fixture.root.location.appendingPathComponent(draft.part.value)
        try fixture.bytes.write(to: part, options: .withoutOverwriting)
        var identity = stat()
        guard lstat(part.path, &identity) == 0 else { throw StoreIssue.storageUnavailable }
        let receipt = try c2Receipt(fixture, intent: intent,
            object: .init(device: UInt64(truncatingIfNeeded: identity.st_dev), inode: UInt64(identity.st_ino)))
        let before = try Data(contentsOf: part)
        let issue = await c2Issue {
            try await handoff.persistIntent(intent)
            try await handoff.persistValidatedReceipt(receipt)
        }
        #expect(issue == nil)
        #expect(try Data(contentsOf: part) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        await library.close()
    }

    @Test func completeUnpublishedReceiptStaysPendingReviewAndIsNeverAutoPublished() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture), handoff = DownloadRegistrationHandoff(library: library)
        let startIssue = await c2Issue { try await handoff.persistIntent(intent) }
        #expect(startIssue == nil)
        guard startIssue == nil else { await library.close(); return }
        let draft = try c2Receipt(fixture, intent: intent)
        let part = fixture.root.location.appendingPathComponent(draft.part.value)
        try fixture.bytes.write(to: part, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: part); try handle.synchronize(); try handle.close()
        var object = stat()
        guard lstat(part.path, &object) == 0 else { await library.close(); throw StoreIssue.storageUnavailable }
        let receipt = try c2Receipt(fixture, intent: intent,
            object: .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)))
        let receiptIssue = await c2Issue { try await handoff.persistValidatedReceipt(receipt) }
        #expect(receiptIssue == nil)
        guard receiptIssue == nil else { await library.close(); return }
        do {
            let first = try await handoff.reconcile(), second = try await handoff.reconcile()
            #expect(first.first { $0.operationID == intent.operationID }?.state == .pendingReview)
            #expect(second.first { $0.operationID == intent.operationID }?.state == .pendingReview)
            #expect(try await library.registration(for: intent.operationID) == nil)
        } catch { Issue.record("unpublished receipt reconciliation unavailable") }
        #expect(try Data(contentsOf: part) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value).path))
        await library.close()
    }

    @Test func repeatedOperationCannotReplaceFirstRequestOrCreateASecondIntent() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let first = c2Intent(fixture)
        let different = DownloadRegistrationIntent(libraryID: first.libraryID, operationID: first.operationID,
            attemptID: AttemptID(), batchID: first.batchID, itemID: first.itemID, recordingID: RecordingID(),
            source: first.source, selection: first.selection, mode: first.mode)
        let handoff = DownloadRegistrationHandoff(library: library)
        let initial = await c2Issue { try await handoff.persistIntent(first); try await handoff.persistIntent(first) }
        #expect(initial == nil)
        let conflict = await c2Issue { try await handoff.persistIntent(different) }
        #expect(conflict == .operationConflict)
        await library.close()
    }

    @Test func anAmbiguousTargetCannotBecomeAReusableOriginalByDigestAlone() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let intent = c2Intent(fixture, matchingTargets: 2)
        let issue = await c2Issue { try await DownloadRegistrationHandoff(library: library).persistIntent(intent) }
        #expect(issue == .invalidRequest)
        #expect(try await library.recording(intent.recordingID) == nil)
        await library.close()
    }

    @Test func receiptDTOEncodesDispositionAndStablePathsWithoutConflatingSavedAndRegistered() throws {
        let fixture = try C1Fixture(), intent = c2Intent(fixture)
        let dispositions: [DownloadPublicationDisposition] = [.publishNew, .preserveDifferentContent,
            .reuseVerifiedOriginal(recordingID: intent.recordingID, copy: fixture.registration.copy),
            .replaceConfirmedUnusable(recordingID: intent.recordingID, previousCopyID: CopyID(), reason: .missing)]
        for disposition in dispositions {
            let receipt = try c2Receipt(fixture, intent: intent, disposition: disposition)
            let decoded = try JSONDecoder().decode(DownloadPublicationReceipt.self, from: JSONEncoder().encode(receipt))
            #expect(decoded == receipt)
            #expect(decoded.part != decoded.proposedCopy.relativePath)
            #expect(decoded.intent.attemptID == intent.attemptID && decoded.intent.operationID == intent.operationID)
        }
        #expect(DownloadRegistrationState.savedPendingRegistration != .registered)
    }

    @Test func missingExistingManagedRootIsRejectedWithoutRecreatingAnEmptyLibrary() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let moved = fixture.sandbox.appendingPathComponent("moved-synthetic-library")
        try FileManager.default.moveItem(at: fixture.root.location, to: moved)
        let issue = await c2Issue { try await DownloadRegistrationHandoff(library: library).persistIntent(c2Intent(fixture)) }
        #expect(issue == .rootMissing || issue == .rootIdentityMismatch)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
        #expect(FileManager.default.fileExists(atPath: moved.appendingPathComponent("state/library.sqlite").path))
        await library.close()
    }

    @Test func existingP1FileStoreUsesStrictReceiverAndProducesARealUnregisteredCopy() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let source = fixture.registration.source
        let request = DownloadRequest(session: .init(generation: UUID(), identity: .verifiedSerial(source.verifiedSerial),
            firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5")),
            entry: .init(index: "1", originalName: source.originalName, recordedTime: source.recordedTime,
                         byteCount: source.byteCount), candidate: .none)
        func u32(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }) }
        let count = UInt32(fixture.bytes.count)
        let wire = try Frame(command: 0x0245, body: u32(count)).encoded()
            + Frame(command: 0x0345, body: u32(count) + fixture.bytes).encoded()
            + Frame(command: 0x0445, body: u32(count)).encoded()
        let receiver = try DownloadReception(request: request,
            directory: DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory))
        try receiver.feed(wire, at: .zero)
        let copy = try receiver.finishWindow(at: .zero)
        #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        #expect(try await library.registration(for: fixture.registration.operationID) == nil)
        receiver.cancel() // P1 saved winner is retained, not misreported as unsaved.
        #expect(try Data(contentsOf: copy.location) == fixture.bytes)
        await library.close()
    }
}
#endif
