import Foundation
import KoeDownload
import KoeSession
import KoeProtocol

// Diagnostic RED-phase adapter, NOT the managed download policy. Observation
// errors are captured, not acknowledged to the queue. In particular this does
// NOT protect a receipt-owned part or block continuation on registration error.
// It exists to exercise the real boundaries before choosing the final protocol.
public struct DownloadRegistrationAdapterObservation: Sendable {
    public let intent: DownloadRegistrationIntent?
    public let receipt: DownloadPublicationReceipt?
    public let resolution: DownloadRegistrationResolution?
    public let issue: StoreIssue?
}
public actor DownloadRegistrationAdapter {
    private let library: KoeLibrary
    private let selection: ListingSelection
    private let verifier: DownloadSelectionVerifier
    private let batchID: BatchID
    private let mode: DownloadRegistrationMode
    private let selectionID = UUID()
    private var observations: [UUID: DownloadRegistrationAdapterObservation] = [:]
    public init(library: KoeLibrary, selection: ListingSelection, sessions: any SessionProviding,
                lists: any ListProviding, batchID: BatchID = BatchID(), mode: DownloadRegistrationMode = .ordinary) {
        self.library = library; self.selection = selection; self.batchID = batchID; self.mode = mode
        verifier = DownloadSelectionVerifier(sessions: sessions, lists: lists, baseline: selection.userSnapshot)
    }
    public nonisolated func asynchronousProbe() -> DownloadPublicationProbe {
        DownloadPublicationProbe(asynchronous: { [self] phase, context in await observe(phase, context) })
    }
    public func observation(for attempt: UUID) -> DownloadRegistrationAdapterObservation? { observations[attempt] }
    public func observe(_ phase: DownloadPublicationProbePhase, _ context: DownloadPublicationProbeContext) async {
        do { try await handle(phase, context) }
        catch {
            let old = observations[context.attemptID]
            observations[context.attemptID] = .init(intent: old?.intent, receipt: old?.receipt,
                resolution: old?.resolution, issue: error as? StoreIssue ?? .storageUnavailable)
        }
    }
    private func checkedLayout(_ context: DownloadPublicationProbeContext) async throws -> LibraryLayout {
        let layout = try await library.validateManagedRoot()
        guard context.directory.standardizedFileURL == layout.audioDirectory.standardizedFileURL else { throw StoreIssue.rootIdentityMismatch }
        return layout
    }
    private func checkedSelection(_ context: DownloadPublicationProbeContext) async throws {
        let expected = DownloadRequest(session: selection.session, entry: selection.entry,
            candidate: selection.candidate, forceDownload: selection.forceDownload)
        // ListingSelection has no public memberwise initializer: it is minted
        // by actual RecordingListing.prepareSelection, then freshly verified.
        guard selection.downloadRequired, context.request == expected,
              case .unchanged = await verifier.check(context.request) else { throw StoreIssue.invalidRequest }
    }
    private func handle(_ phase: DownloadPublicationProbePhase, _ context: DownloadPublicationProbeContext) async throws {
        switch phase {
        case .beforeRequest:
            let layout = try await checkedLayout(context)
            try await checkedSelection(context)
            guard case .verifiedSerial(let serial) = context.request.session.identity,
                  let count = selection.userSnapshot.independentCount, count > 0 else { throw StoreIssue.invalidRequest }
            if observations[context.attemptID]?.intent != nil { throw StoreIssue.operationConflict }
            let time = try ListResponse.normalizedRecordingTime(context.request.entry.recordedTime)
            let matches = try selection.userSnapshot.entries.filter { entry in
                let normalized = try ListResponse.normalizedRecordingTime(entry.recordedTime)
                return entry.originalName == context.request.entry.originalName && entry.byteCount == context.request.entry.byteCount && normalized == time
            }.count
            guard matches == 1 else { throw StoreIssue.invalidRequest }
            let source = RecordingSource(id: SourceID(), verifiedSerial: serial, originalName: context.request.entry.originalName,
                recordedTime: context.request.entry.recordedTime, byteCount: context.request.entry.byteCount)
            let intent = DownloadRegistrationIntent(libraryID: layout.root.libraryID, operationID: OperationID(),
                attemptID: AttemptID(context.attemptID), batchID: batchID, itemID: ItemID(context.itemID), recordingID: RecordingID(),
                source: source, selection: .init(sessionGeneration: context.request.session.generation,
                    selectionID: selectionID, independentCount: UInt32(count), observedCount: UInt32(selection.userSnapshot.entries.count), matchingTargets: UInt32(matches)),
                mode: mode == .manualRetry ? .manualRetry : (selection.forceDownload ? .forcedDownload : .ordinary))
            try await DownloadRegistrationHandoff(library: library).persistIntent(intent)
            observations[context.attemptID] = .init(intent: intent, receipt: nil, resolution: nil, issue: nil)
        case .prepared:
            _ = try await checkedLayout(context)
            try await checkedSelection(context)
            guard let old = observations[context.attemptID], let intent = old.intent,
                  intent.attemptID.rawValue == context.attemptID, let material = context.prepared,
                  material.partialLocation.deletingLastPathComponent().standardizedFileURL == context.directory.standardizedFileURL,
                  material.destination.deletingLastPathComponent().standardizedFileURL == context.directory.standardizedFileURL else { throw StoreIssue.invalidRequest }
            let disposition: DownloadPublicationDisposition
            switch material.disposition {
            case .publishNew: disposition = .publishNew
            case .reuseVerifiedOriginal(let original):
                let candidates = try await library.candidates(matching: intent.source)
                let matching = candidates.filter {
                    $0.copy.relativePath.value == "audio/" + original.location.lastPathComponent
                        && $0.copy.sha256 == original.contentDigest && $0.copy.byteCount == original.byteCount
                }
                guard Set(matching.map(\.recordingID)).count == 1, matching.count == 1, let candidate = matching.first else { throw StoreIssue.operationConflict }
                disposition = .reuseVerifiedOriginal(recordingID: candidate.recordingID, copy: candidate.copy)
            }
            let copy = LibraryCopy(id: CopyID(), relativePath: try ManagedRelativePath("audio/" + material.destination.lastPathComponent),
                byteCount: material.byteCount, sha256: material.contentDigest, evidence: .p1StrictOgg)
            let receipt = DownloadPublicationReceipt(intent: intent,
                part: try ManagedRelativePath("audio/" + material.partialLocation.lastPathComponent), proposedCopy: copy,
                partObject: .init(device: material.device, inode: material.inode), disposition: disposition)
            try await DownloadRegistrationHandoff(library: library).persistValidatedReceipt(receipt)
            observations[context.attemptID] = .init(intent: intent, receipt: receipt, resolution: nil, issue: nil)
        case .beforeResult:
            guard let old = observations[context.attemptID], let intent = old.intent,
                  let report = context.report, case .saved = report.download else { return }
            let values = try await DownloadRegistrationHandoff(library: library).reconcile()
            let value = values.first { $0.operationID == intent.operationID }
            observations[context.attemptID] = .init(intent: intent, receipt: old.receipt, resolution: value, issue: nil)
        default: break
        }
    }
}
