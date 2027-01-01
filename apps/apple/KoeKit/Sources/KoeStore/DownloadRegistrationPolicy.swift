import Foundation
import KoeDownload
import KoeSession
import KoeProtocol

// Concrete durable policy. The observer is optional diagnostics only; every
// control decision is returned through ManagedDownloadPolicy's typed methods.
public actor DownloadRegistrationPolicy: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    private struct Operation {
        let id: UUID
        let context: ManagedDownloadContext
        var permit: ManagedDownloadPermit?
        var permitID: UUID?
        var intent: DownloadRegistrationIntent?
        var receipt: DownloadPublicationReceipt?
        var plan: ManagedPublicationPlan?
        var material: UUID?
        var busy = true
        var resolution: DownloadRegistrationResolution?
        var issue: StoreIssue?
    }
    private let library: KoeLibrary
    private let selections: [ListingSelection]
    // How a selection is checked before its file request. There is no "skip" case:
    // Wi-Fi needs the evidence of a list check that really succeeded.
    private enum Review: Sendable {
        case live(any SessionProviding, any ListProviding)
        case approvedBatch(WiFiBatchApproval)
    }
    private let review: Review
    // How far one check goes. The whole list is read exactly once for each file, as late
    // as possible: directly before its request. `begin` only refuses what is already
    // known to have ended, so a list change is found after the intent has been written.
    private enum Depth: Sendable { case local, beforeIntent, beforeRequest }
    private let batchID: BatchID
    private let mode: DownloadRegistrationMode
    private let observer: ManagedPublicationObserver?
    private var operations: [UUID: Operation] = [:]
    public init(library: KoeLibrary, selection: ListingSelection, sessions: any SessionProviding,
                lists: any ListProviding, batchID: BatchID = BatchID(), mode: DownloadRegistrationMode = .ordinary,
                observer: ManagedPublicationObserver? = nil) {
        self.library = library; selections = [selection]; review = .live(sessions, lists)
        self.batchID = batchID; self.mode = mode; self.observer = observer
    }
    public init(library: KoeLibrary, selections: [ListingSelection], sessions: any SessionProviding,
                lists: any ListProviding, batchID: BatchID = BatchID(), mode: DownloadRegistrationMode = .ordinary,
                observer: ManagedPublicationObserver? = nil) {
        self.library = library; self.selections = selections; review = .live(sessions, lists)
        self.batchID = batchID; self.mode = mode; self.observer = observer
    }
    // Wi-Fi only. While the hotspot is open the card's list cannot be read, so the
    // whole batch was checked once before; each file is then held to that approval,
    // the same card and an open hotspot. Library, capacity, ownership, receipt and
    // registration rules are the same code as above.
    public init(library: KoeLibrary, selections: [ListingSelection], approvedBatch: WiFiBatchApproval,
                batchID: BatchID = BatchID(), mode: DownloadRegistrationMode = .ordinary,
                observer: ManagedPublicationObserver? = nil) {
        self.library = library; self.selections = selections; review = .approvedBatch(approvedBatch)
        self.batchID = batchID; self.mode = mode; self.observer = observer
    }
    public nonisolated func accepts(_ request: DownloadRequest) -> Bool {
        selections.filter { request == DownloadRequest(session: $0.session, entry: $0.entry, candidate: $0.candidate, forceDownload: $0.forceDownload) }.count == 1
    }
    public func observation(for attempt: UUID) -> DownloadRegistrationAdapterObservation? {
        guard let value = operations[attempt] else { return nil }
        return .init(intent: value.intent, receipt: value.receipt, resolution: value.resolution, issue: value.issue)
    }
    public func releaseResources(_ context: ManagedDownloadContext) {
        guard let value = operations[context.attemptID], value.context.itemID == context.itemID, value.context.request == context.request, value.context.directory == context.directory else { return }
        operations[context.attemptID]?.permit = nil; operations[context.attemptID]?.plan = nil
    }
    private func owned(_ context: ManagedDownloadContext, id: UUID, permit: ManagedDownloadPermit? = nil) throws -> Operation {
        guard let value = operations[context.attemptID], value.id == id, value.context.itemID == context.itemID,
              value.context.request == context.request, value.context.directory == context.directory else { throw StoreIssue.operationConflict }
        if let permit { guard value.permitID == permit.id, permit.itemID == context.itemID, permit.attemptID == context.attemptID else { throw StoreIssue.operationConflict } }
        return value
    }
    private func selection(_ context: ManagedDownloadContext) throws -> ListingSelection {
        let matching = selections.filter { context.request == DownloadRequest(session: $0.session, entry: $0.entry, candidate: $0.candidate, forceDownload: $0.forceDownload) }
        guard matching.count == 1, let selected = matching.first, selected.downloadRequired else { throw StoreIssue.invalidRequest }
        return selected
    }
    private func check(_ context: ManagedDownloadContext, id: UUID, permit: ManagedDownloadPermit?, depth: Depth = .local) async throws {
        let layout = try await library.validateManagedRoot(); _ = try owned(context, id: id, permit: permit)
        guard ManagedPublicationDirectoryPath.same(layout.audioDirectory, context.directory) else { throw StoreIssue.rootIdentityMismatch }
        try permit?.directory.validateNow()
        _ = try selection(context) // immutable pre-request binding remains required
        guard depth != .local else { return } // after the request, never touch the card/session/list
        let selected = try selection(context)
        let result: DownloadVerification
        switch review {
        case .live(let sessions, let lists):
            let verifier = DownloadSelectionVerifier(sessions: sessions, lists: lists, baseline: selected.userSnapshot)
            if depth == .beforeRequest { result = await verifier.check(context.request) }
            else { result = await verifier.refusalWithoutListRead(context.request) ?? .unchanged }
        case .approvedBatch(let approval):
            result = await approval.confirm(context.request, listedIn: selected.userSnapshot)
        }
        _ = try owned(context, id: id, permit: permit)
        guard case .unchanged = result else { throw StoreIssue.invalidRequest }
        _ = try await library.validateManagedRoot(); _ = try owned(context, id: id, permit: permit)
        try permit?.directory.validateNow()
    }
    public func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        guard operations[context.attemptID] == nil else { throw StoreIssue.operationConflict }
        let id = UUID(); operations[context.attemptID] = Operation(id: id, context: context)
        do {
            try await check(context, id: id, permit: nil, depth: .beforeIntent)
            let directory = try await library.withValidatedDatabase { try $0.managedDownloadDirectory() }
            _ = try owned(context, id: id)
            try directory.validateCapacity(for: context.request.entry.byteCount)
            guard directory.matches(context.directory), case .verifiedSerial(let serial) = context.request.session.identity else { throw StoreIssue.invalidRequest }
            let selected = try selection(context), time = try ListResponse.normalizedRecordingTime(context.request.entry.recordedTime)
            let matches = try selected.userSnapshot.entries.filter { entry in
                let normalized = try ListResponse.normalizedRecordingTime(entry.recordedTime)
                return entry.originalName == context.request.entry.originalName && entry.byteCount == context.request.entry.byteCount && normalized == time
            }.count
            guard matches == 1, let count = selected.userSnapshot.independentCount, count > 0 else { throw StoreIssue.invalidRequest }
            let intent = DownloadRegistrationIntent(libraryID: library.root.libraryID, operationID: OperationID(), attemptID: AttemptID(context.attemptID),
                batchID: batchID, itemID: ItemID(context.itemID), recordingID: RecordingID(),
                source: .init(id: SourceID(), verifiedSerial: serial, originalName: context.request.entry.originalName,
                              recordedTime: context.request.entry.recordedTime, byteCount: context.request.entry.byteCount),
                selection: .init(sessionGeneration: context.request.session.generation, selectionID: UUID(), independentCount: UInt32(count),
                                 observedCount: UInt32(selected.userSnapshot.entries.count), matchingTargets: UInt32(matches)),
                mode: mode == .manualRetry ? .manualRetry : (selected.forceDownload ? .forcedDownload : .ordinary))
            try await DownloadRegistrationHandoff(library: library, observer: observer).persistIntent(intent)
            _ = try owned(context, id: id)
            let permit = ManagedDownloadPermit(operationID: intent.operationID.rawValue, context: context, directory: directory, observer: observer)
            operations[context.attemptID]?.permitID = permit.id
            operations[context.attemptID]?.intent = intent; operations[context.attemptID]?.permit = permit; operations[context.attemptID]?.busy = false
            return permit
        } catch { operations[context.attemptID]?.permit = nil; operations[context.attemptID]?.plan = nil; operations[context.attemptID]?.issue = error as? StoreIssue ?? .storageUnavailable; throw error }
    }
    public func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        guard let existing = operations[context.attemptID] else { throw StoreIssue.operationConflict }
        let current = try owned(context, id: existing.id, permit: permit)
        do {
            try await check(context, id: current.id, permit: permit, depth: .beforeRequest)
            try permit.directory.validateCapacity(for: context.request.entry.byteCount)
        } catch {
            // The intent stays without a receipt: no file was requested for it.
            if operations[context.attemptID]?.id == current.id { operations[context.attemptID]?.issue = error as? StoreIssue ?? .storageUnavailable }
            throw error
        }
    }
    public func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        guard let current = operations[context.attemptID] else { throw StoreIssue.operationConflict }
        _ = try owned(context, id: current.id, permit: permit)
        if let plan = current.plan { guard current.material == material.identifier else { throw StoreIssue.operationConflict }; return plan }
        guard !current.busy, let intent = current.intent else { throw StoreIssue.operationConflict }
        operations[context.attemptID]?.busy = true
        operations[context.attemptID]?.material = material.identifier
        do {
            try await check(context, id: current.id, permit: permit)
            guard permit.directory.matches(material.partialLocation.deletingLastPathComponent()), permit.directory.matches(material.destination.deletingLastPathComponent()) else { throw StoreIssue.unsafeRelativePath }
            let copy = LibraryCopy(id: CopyID(), relativePath: try ManagedRelativePath("audio/" + material.destination.lastPathComponent), byteCount: material.byteCount,
                                   sha256: material.contentDigest, evidence: .p1StrictOgg)
            let selected = try await library.withValidatedDatabase { try $0.selectDownloadDisposition(intent, proposed: copy) }
            _ = try owned(context, id: current.id, permit: permit)
            let receipt = DownloadPublicationReceipt(intent: intent, part: try ManagedRelativePath("audio/" + material.partialLocation.lastPathComponent),
                proposedCopy: copy, partObject: .init(device: material.device, inode: material.inode), disposition: selected.disposition)
            try await DownloadRegistrationHandoff(library: library, observer: observer).persistValidatedReceipt(receipt)
            _ = try owned(context, id: current.id, permit: permit)
            let plan = ManagedPublicationPlan(permit: permit, material: material, disposition: selected.physical, validateOriginal: selected.validateOriginal)
            operations[context.attemptID]?.receipt = receipt; operations[context.attemptID]?.plan = plan; operations[context.attemptID]?.material = material.identifier
            operations[context.attemptID]?.busy = false
            return plan
        } catch { operations[context.attemptID]?.busy = false; operations[context.attemptID]?.permit = nil; operations[context.attemptID]?.plan = nil; operations[context.attemptID]?.issue = error as? StoreIssue ?? .storageUnavailable; throw error }
    }
    public func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws {
        guard let current = operations[context.attemptID], current.material == plan.materialID else { throw StoreIssue.operationConflict }
        _ = try owned(context, id: current.id, permit: permit)
        try await check(context, id: current.id, permit: permit)
        try plan.validateOriginal?()
    }
    private func acknowledgement(_ value: DownloadRegistrationResolution?, permit: ManagedDownloadPermit) -> ManagedRegistrationAcknowledgement {
        let state: ManagedRegistrationState
        switch value?.state {
        case .registered: state = .registered
        case .savedPendingRegistration: state = .savedPendingRegistration
        case .pendingReview: state = .pendingReview
        default: state = .unknown
        }
        return .init(operationID: permit.operationID, attemptID: permit.attemptID, state: state,
            recordingID: value?.registered?.registration.recordingID.rawValue, copyID: value?.registered?.registration.copy.id.rawValue)
    }
    public func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        guard let current = operations[context.attemptID], current.material == plan.materialID else { throw StoreIssue.operationConflict }
        _ = try owned(context, id: current.id, permit: permit)
        guard let receipt = current.receipt else { throw StoreIssue.operationConflict }
        switch plan.disposition {
        case .reuseVerifiedOriginal(let original): guard copy == original else { throw StoreIssue.operationConflict }
        case .publishNew:
            guard ManagedPublicationDirectoryPath.same(copy.location, library.root.location.appendingPathComponent(receipt.proposedCopy.relativePath.value)),
                  copy.byteCount == receipt.proposedCopy.byteCount, copy.contentDigest == receipt.proposedCopy.sha256 else { throw StoreIssue.operationConflict }
        }
        let value = try await DownloadRegistrationHandoff(library: library, observer: observer).commit(OperationID(permit.operationID))
        _ = try owned(context, id: current.id, permit: permit)
        operations[context.attemptID]?.resolution = value
        if value.state == .registered {
            operations[context.attemptID]?.permit = nil; operations[context.attemptID]?.plan = nil
        }
        return acknowledgement(value, permit: permit)
    }
    public func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        guard let current = operations[context.attemptID], current.material == plan.materialID else { throw StoreIssue.operationConflict }
        _ = try owned(context, id: current.id, permit: permit)
        let value = try await DownloadRegistrationHandoff(library: library).resolution(for: OperationID(permit.operationID))
        _ = try owned(context, id: current.id, permit: permit)
        operations[context.attemptID]?.resolution = value
        // The caller already owns the exact permit/plan needed for local review
        // or a commit retry. Keep only immutable IDs and durable observations here.
        operations[context.attemptID]?.permit = nil; operations[context.attemptID]?.plan = nil
        return acknowledgement(value, permit: permit)
    }
}
private enum ManagedPublicationDirectoryPath {
    static func same(_ first: URL, _ second: URL) -> Bool {
        func path(_ value: URL) -> String {
            let raw = value.standardizedFileURL.path
            return raw.hasPrefix("/var/") || raw.hasPrefix("/tmp/") ? "/private" + raw : raw
        }
        return path(first) == path(second)
    }
}
public struct DownloadRegistrationPolicyRouter: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    private let policies: [DownloadRegistrationPolicy]
    public init(_ policies: [DownloadRegistrationPolicy]) { self.policies = policies }
    private func policy(_ context: ManagedDownloadContext) throws -> DownloadRegistrationPolicy {
        let found = policies.filter { $0.accepts(context.request) }; guard found.count == 1, let value = found.first else { throw StoreIssue.invalidRequest }; return value
    }
    public func releaseResources(_ context: ManagedDownloadContext) async {
        if let owner = try? policy(context) { await owner.releaseResources(context) }
    }
    public func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await policy(context).begin(context) }
    public func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws { try await policy(context).validateRequest(context, permit: permit) }
    public func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await policy(context).prepare(context, permit: permit, material: material) }
    public func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws { try await policy(context).validatePublication(context, permit: permit, plan: plan) }
    public func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await policy(context).commit(context, permit: permit, plan: plan, copy: copy) }
    public func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await policy(context).lookup(context, permit: permit, plan: plan) }
}
