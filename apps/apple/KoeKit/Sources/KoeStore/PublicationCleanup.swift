import Foundation
import GRDB
import KoeDownload

// Evaluates and settles leftovers of C2 publications. C2 remains the authority
// for receipts, dispositions and registration; this file only reads those facts,
// re-verifies files with the shared strict inspection, and removes one redundant
// temporary name when both agree.
private struct RepairEvidence {
    let resolution: DownloadRegistrationResolution
    let receipt: DownloadPublicationReceipt
    var part: String { leaf(receipt.part) }
    // The file the committed registration points at: the kept original for a
    // reuse, otherwise the newly published target.
    var formalCopy: LibraryCopy {
        if case .reuseVerifiedOriginal(_, let original) = receipt.disposition { return original }
        return receipt.proposedCopy
    }
    var reusesOriginal: Bool { formalCopy != receipt.proposedCopy }
}
private struct RepairFiles {
    let formal: LocalRepairFormalFile
    let temporary: LocalRepairTemporaryFile
    let part: ManagedNamedObject?
    let formalProof: LibraryInspectedFile?
    let partProof: LibraryInspectedFile?
}
// `try?` would merge "really absent" with "could not look"; keep them apart.
private enum NameState {
    case absent, present(ManagedNamedObject), unreadable
    init(_ directory: ManagedPublicationDirectory, _ name: String) {
        do { self = try directory.namedObject(name).map(NameState.present) ?? .absent } catch { self = .unreadable }
    }
    var object: ManagedNamedObject? { if case .present(let value) = self { return value }; return nil }
    var isAbsent: Bool { if case .absent = self { return true }; return false }
}
private func leaf(_ path: ManagedRelativePath) -> String { String(path.value.split(separator: "/").last ?? "") }

extension LibraryDatabase {
    // Operations that carry a receipt. An intent without one never bound a file,
    // so nothing on disk can be attributed to it.
    private func receiptOperations() throws -> [OperationID] {
        try validatedRead { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 else { return [] }
            return try String.fetchAll(db, sql: "SELECT operation_id FROM download_registration_handoffs WHERE receipt_json IS NOT NULL ORDER BY rowid").map {
                guard let id = UUID(uuidString: $0) else { throw StoreIssue.storageUnavailable }; return OperationID(id)
            }
        }
    }
    // downloadResolution runs C2's full receipt, checksum and committed-match
    // validation on this very row first; decoding afterwards only projects it.
    private func repairEvidence(_ operation: OperationID) throws -> RepairEvidence? {
        guard let resolution = try downloadResolution(operation) else { return nil }
        let data = try validatedRead { try Data.fetchOne($0, sql: "SELECT receipt_json FROM download_registration_handoffs WHERE operation_id=?", arguments: [Self.key(operation)]) }
        guard let data else { return nil }
        guard let receipt = try? JSONDecoder().decode(DownloadPublicationReceipt.self, from: data), receipt.intent.operationID == operation else { throw StoreIssue.storageUnavailable }
        return .init(resolution: resolution, receipt: receipt)
    }
    private func repairFiles(_ evidence: RepairEvidence, in directory: ManagedPublicationDirectory) throws -> RepairFiles {
        let receipt = evidence.receipt
        let partState = NameState(directory, evidence.part), part = partState.object
        if case .unreadable = partState {
            try directory.validateNow() // an unavailable directory is not a conflicting object
            return .init(formal: .unverified, temporary: .unverified, part: nil, formalProof: nil, partProof: nil)
        }
        if let part, DownloadLiveTemporaries.owns(part) { return .init(formal: .unverified, temporary: .inUse, part: part, formalProof: nil, partProof: nil) }
        let formalState = NameState(directory, leaf(evidence.formalCopy.relativePath))

        var formal = LocalRepairFormalFile.unverified, formalProof: LibraryInspectedFile?
        if evidence.reusesOriginal {
            switch try? inspectReusableDownloadCopy(evidence.formalCopy) {
            case .verified(let proof): formal = .verified; formalProof = proof
            case .missing: formal = .missing
            case .damaged: formal = .damaged
            case nil: formal = .unverified
            }
        } else if formalState.isAbsent {
            formal = [.registered, .savedPendingRegistration].contains(evidence.resolution.state) ? .missing : .notPublished
        } else if let proof = try? inspectDownloadPublished(receipt) { formal = .verified; formalProof = proof }

        guard let part else { return .init(formal: formal, temporary: .absent, part: nil, formalProof: formalProof, partProof: nil) }
        if !evidence.reusesOriginal, !formalState.isAbsent {
            let shared = formal == .verified && formalState.object == part && part.linkCount == 2
            return .init(formal: formal, temporary: shared ? .redundantName : .unverified, part: part, formalProof: formalProof, partProof: nil)
        }
        // Exact receipt inode, single link, strict content; the proposed target absent.
        guard let partProof = try? inspectDownloadPart(receipt, unpublished: true) else {
            return .init(formal: formal, temporary: .unverified, part: part, formalProof: formalProof, partProof: nil)
        }
        let duplicate = evidence.reusesOriginal && formal == .verified && evidence.formalCopy.sha256 == receipt.proposedCopy.sha256
            && evidence.formalCopy.byteCount == receipt.proposedCopy.byteCount && formalState.object?.inode != part.inode
        return .init(formal: formal, temporary: duplicate ? .redundantDuplicate : .completeUnpublished, part: part, formalProof: formalProof, partProof: partProof)
    }
    private func repairAction(_ state: DownloadRegistrationState, _ files: RepairFiles) -> LocalRepairAction {
        if files.temporary == .inUse { return .waitForActiveDownload }
        if state == .registered {
            switch files.temporary {
            case .absent: return .none
            case .redundantName, .redundantDuplicate: return .cleanRedundantTemporary
            default: return .reviewLocally
            }
        }
        // Saved before but currently missing can still return with its folder.
        if files.formal == .verified || state == .savedPendingRegistration { return .recheckLocally }
        return .reviewLocally // complete but unpublished: never published from here
    }

    func localRepairReport(registrationStillRefused: Bool) throws -> LocalRepairReport {
        try validate()
        let directory = try managedDownloadDirectory()
        var items: [LocalRepairItem] = []
        for operation in try receiptOperations() {
            let evidence: RepairEvidence
            do { guard let value = try repairEvidence(operation) else { continue }; evidence = value }
            catch {
                try validate() // a vanished library is refused as a whole, not itemized
                items.append(.init(operationID: operation, attemptID: nil, registration: nil, recordingID: nil,
                                   formalFile: .unverified, temporaryFile: .unverified, action: .reviewLocally))
                continue
            }
            // Settled and already clean: do not hash a healthy library's audio.
            if evidence.resolution.state == .registered, NameState(directory, evidence.part).isAbsent { continue }
            let files = try repairFiles(evidence, in: directory)
            items.append(.init(operationID: operation, attemptID: evidence.resolution.attemptID, registration: evidence.resolution.state,
                               recordingID: evidence.resolution.registered?.registration.recordingID, formalFile: files.formal,
                               temporaryFile: files.temporary, action: repairAction(evidence.resolution.state, files)))
        }
        let known = try knownAudioNames(), unknown = try directory.entryNames().filter { !known.contains($0) && $0 != ".DS_Store" }
        let temporaries = unknown.filter { $0.hasPrefix(".partial-") }.count
        return .init(items: items, unattributedTemporaries: temporaries, unattributedFiles: unknown.count - temporaries, registrationStillRefused: registrationStillRefused)
    }
    private func knownAudioNames() throws -> Set<String> {
        try validatedRead { db in
            var paths = try String.fetchAll(db, sql: "SELECT relative_path FROM local_copies")
            if try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='download_registration_handoffs'") == 1 {
                paths += try String.fetchAll(db, sql: "SELECT part_path FROM download_registration_handoffs WHERE part_path IS NOT NULL UNION SELECT target_path FROM download_registration_handoffs WHERE target_path IS NOT NULL")
            }
            return Set(paths.compactMap { $0.split(separator: "/").last.map(String.init) })
        }
    }

    // `synchronize` is replaceable only by in-module tests, to refuse a sync.
    func localRepairRecheck(synchronize: (ManagedPublicationDirectory) throws -> Void = { try $0.synchronizeEntries() }) throws -> LocalRepairReport {
        try validate()
        let directory = try managedDownloadDirectory()
        var refused = false
        for operation in try receiptOperations() {
            guard let evidence = try? repairEvidence(operation), evidence.resolution.state != .registered else { continue }
            if let part = NameState(directory, evidence.part).object, DownloadLiveTemporaries.owns(part) { continue }
            do {
                // A name published before the fault may never have reached a
                // successful directory sync. Prove that before registering it.
                try synchronize(directory)
                _ = try reconcileDownload(operation, recovered: true)
                if let after = try repairEvidence(operation), after.resolution.state != .registered,
                   try repairFiles(after, in: directory).formal == .verified { refused = true }
            } catch { try validate(); refused = true }
        }
        return try localRepairReport(registrationStillRefused: refused)
    }

    func cleanRedundantTemporary(_ operation: OperationID, observer: (@Sendable (LocalRepairBoundary) -> Void)?) throws -> LocalRepairCleanupResult {
        try validate()
        func kept(_ reason: LocalRepairRetentionReason) -> LocalRepairCleanupResult {
            .init(operationID: operation, outcome: .retained(reason), directorySynced: false, formalCopyVerifiedAfterwards: false)
        }
        let found: RepairEvidence?
        do { found = try repairEvidence(operation) } catch { try validate(); return kept(.evidenceUnreadable) }
        guard let evidence = found else {
            guard try downloadResolution(operation) != nil else { throw StoreIssue.notFound }
            return kept(.notCommitted)
        }
        guard evidence.resolution.state == .registered, evidence.resolution.registered?.registration.copy == evidence.formalCopy else { return kept(.notCommitted) }
        let directory: ManagedPublicationDirectory, files: RepairFiles
        do { directory = try managedDownloadDirectory(); files = try repairFiles(evidence, in: directory) }
        catch { try validate(); return kept(.storageUnavailable) }
        switch files.temporary {
        case .absent:
            // Also completes a sync that failed after an earlier removal.
            let synced = (try? directory.synchronizeEntries()) != nil
            return .init(operationID: operation, outcome: .alreadyClean, directorySynced: synced, formalCopyVerifiedAfterwards: files.formal == .verified)
        case .inUse: return kept(.activeDownload)
        case .completeUnpublished: return kept(.formalCopyUnverified)
        case .unverified:
            // Name the cause precisely: a foreign object behind the temporary
            // name, or a formal file that no longer proves itself.
            return kept(files.part?.inode == evidence.receipt.partObject.inode && files.formal != .verified ? .formalCopyUnverified : .temporaryConflict)
        case .redundantName, .redundantDuplicate: break
        }
        guard let part = files.part, let formalProof = files.formalProof else { return kept(.formalCopyUnverified) }
        let sharedName = files.temporary == .redundantName ? leaf(evidence.formalCopy.relativePath) : nil
        observer?(.beforeTemporaryUnlink)
        do { try formalProof.validate() } catch { try validate(); return kept(.formalCopyUnverified) }
        do { try files.partProof?.validate() } catch { try validate(); return kept(.temporaryConflict) }
        do { try directory.removeRedundantTemporary(evidence.part, expected: part, sharing: sharedName) }
        catch { try validate(); return kept(.storageUnavailable) }
        observer?(.afterTemporaryUnlink)
        let synced = (try? directory.synchronizeEntries()) != nil
        let verified: Bool
        if sharedName == nil { verified = (try? formalProof.validate()) != nil }
        else { verified = (try? inspectDownloadPublished(evidence.receipt)) != nil } // link count changed: inspect afresh
        return .init(operationID: operation, outcome: .removed, directorySynced: synced, formalCopyVerifiedAfterwards: verified)
    }
}
