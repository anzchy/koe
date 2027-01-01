#if os(macOS)
import Foundation
import Testing
import GRDB
import KoeDownload
import KoeProtocol
import KoeSession
@testable import KoeStore

private enum ReuseAcceptanceBoundary: Equatable, Sendable { case oldInspection, temporaryUnlink }
private enum ReuseAcceptanceFault: Error { case temporarilyUnavailable }

// One trace per isolated library. The hook is inert during initial registration.
// All state crossing synchronous observer / async queue boundaries is locked.
private final class ReuseAcceptanceTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let boundary: ReuseAcceptanceBoundary
    private let inject: Bool
    private let bytes: Data
    private var original: URL?
    private var held: URL?
    private var material: DownloadPreparedPublication?
    private var operation: UUID?
    private var events: [String] = []
    private var inspections = 0
    private var faults = 0
    init(_ boundary: ReuseAcceptanceBoundary, inject: Bool, bytes: Data) {
        self.boundary = boundary; self.inject = inject; self.bytes = bytes
    }
    func configure(original: URL, held: URL) {
        lock.lock(); defer { lock.unlock() }
        self.original = original; self.held = held
    }
    func bind(_ value: DownloadPreparedPublication, operation: UUID) throws {
        // This is reached only AFTER real reception.prepareWindow validated the
        // complete new part. No Store inspection of that part has happened yet.
        let actual = try Data(contentsOf: value.partialLocation)
        #expect(actual == bytes)
        try DownloadOgg.validate(actual)
        lock.lock(); defer { lock.unlock() }
        #expect(material == nil)
        #expect(self.operation == operation)
        material = value; events.append("completePartBound")
    }
    func inspect(_ releaseLockAvailable: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard material != nil else { return } // initial managed registration
        #expect(!releaseLockAvailable)
        inspections += 1
        events.append("inspection:\(inspections)")
        // First Store file validation after prepare entry is the old copy's
        // verifyContent -> validate in selectDownloadDisposition, before receipt.
        if boundary == .oldInspection && inject && faults == 0 {
            #expect(inspections == 1)
            #expect(!events.contains("receiptBefore"))
            #expect(try Data(contentsOf: #require(original)) == bytes)
            #expect(try Data(contentsOf: #require(material).partialLocation) == bytes)
            faults += 1; events.append("oldInspectionUnavailable")
            throw ReuseAcceptanceFault.temporarilyUnavailable
        }
    }
    func observe(_ phase: ManagedPublicationBoundary, operation: UUID) {
        lock.lock(); defer { lock.unlock() }
        if let previous = self.operation { #expect(previous == operation) }
        else { self.operation = operation }
        events.append(phase.rawValue)
        guard phase == .beforeTemporaryUnlink else { return }
        // Assert the causal prefix INSIDE the observer, before moving anything.
        #expect(events.contains("receiptAfter"))
        #expect(events.contains("transactionCommitted"))
        #expect(events.contains("reuseBeforeDiscard"))
        do {
            let part = try #require(material).partialLocation
            let old = try #require(original)
            #expect(try Data(contentsOf: part) == bytes)
            #expect(try Data(contentsOf: old) == bytes)
            if boundary == .temporaryUnlink && inject {
                let destination = try #require(held)
                try FileManager.default.moveItem(at: old, to: destination)
                #expect(!FileManager.default.fileExists(atPath: old.path))
                #expect(try Data(contentsOf: destination) == bytes)
                faults += 1; events.append("oldMovedAside")
            } else { events.append("oldKeptAtUnlinkBoundary") }
        } catch { Issue.record(error) }
        events.append("unlinkObserverReturned")
    }
    func snapshot() -> (material: DownloadPreparedPublication?, events: [String], inspections: Int, faults: Int) {
        lock.lock(); defer { lock.unlock() }
        return (material, events, inspections, faults)
    }
}

// Observation-only adapter: preserves every real policy decision and lifecycle
// release. It binds the already strict-validated material BEFORE base.prepare,
// because Queue's .prepared probe runs only AFTER base.prepare succeeds.
private struct ReuseAcceptancePolicy: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    let trace: ReuseAcceptanceTrace
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        try await base.validateRequest(c, permit: permit)
    }
    func prepare(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        try trace.bind(material, operation: permit.operationID)
        return try await base.prepare(c, permit: permit, material: material)
    }
    func validatePublication(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws {
        try await base.validatePublication(c, permit: permit, plan: plan)
    }
    func commit(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        try await base.commit(c, permit: permit, plan: plan, copy: copy)
    }
    func lookup(_ c: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        try await base.lookup(c, permit: permit, plan: plan)
    }
    func releaseResources(_ c: ManagedDownloadContext) async { await base.releaseResources(c) }
}

private func reuseAcceptanceSetup(library: KoeLibrary, bytes: Data, observer: ManagedPublicationObserver? = nil) async throws -> (DownloadRegistrationPolicy, [DownloadRequest]) {
    let traffic = PR46Traffic()
    let context = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-AC15-16"),
        firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let sessions = PR46Sessions(context, traffic: traffic)
    let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-ac15-16-\($0)",
        recordedTime: "20260101000000", byteCount: UInt64(bytes.count)) }
    let listing = RecordingListing(sessions: sessions, adapter: PR46ListWire(entries: entries, traffic: traffic))
    let snapshot = try await listing.refresh()
    try #require(snapshot.isDownloadReady)
    let choices = [try await listing.prepareSelection(entries[0]), try await listing.prepareSelection(entries[1])]
    return (DownloadRegistrationPolicy(library: library, selections: choices, sessions: sessions, lists: listing, observer: observer),
        choices.map { .init(session: $0.session, entry: $0.entry, candidate: $0.candidate, forceDownload: $0.forceDownload) })
}

private func reuseAcceptanceCounts(_ library: KoeLibrary) async throws -> [Int] {
    try await library.withValidatedDatabase { db in try db.validatedRead { connection in
        [try Int.fetchOne(connection, sql: "SELECT count(*) FROM logical_recordings") ?? -1,
         try Int.fetchOne(connection, sql: "SELECT count(*) FROM local_copies") ?? -1,
         try Int.fetchOne(connection, sql: "SELECT count(*) FROM registration_operations") ?? -1]
    } }
}

private func exerciseReuseAcceptance(_ boundary: ReuseAcceptanceBoundary, inject: Bool) async throws {
    let fixture = try C1Fixture(), bytes = fixture.bytes
    let trace = ReuseAcceptanceTrace(boundary, inject: inject, bytes: bytes)
    let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: .init(inspection: { try trace.inspect($0) }))
    let directory = try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory)
    let (initialPolicy, initialRequests) = try await reuseAcceptanceSetup(library: library, bytes: bytes)
    let initialQueue = DownloadQueue(source: PR46Source(bytes: bytes, traffic: PR46Traffic()), directory: directory, managedPolicy: initialPolicy)
    let initial: DownloadReport
    do {
        let id = try await initialQueue.enqueue(initialRequests[0]), events = await initialQueue.events(for: id)
        try await initialQueue.start(); initial = try await pr46Report(events)
        await initialQueue.shutdown()
    } catch { await initialQueue.shutdown(); await library.close(); throw error }
    var queue: DownloadQueue?
    do {
        let initialAck = try #require(initial.registration)
        try #require(initialAck.permitsContinuation)
        guard case .saved(let original) = initial.download else { throw StoreIssue.invalidCompleteFile }
        let recording = RecordingID(try #require(initialAck.recordingID))
        let key = recording.rawValue.uuidString.lowercased()
        try await library.withValidatedDatabase { db in try db.validatedWrite {
            try $0.execute(sql: "UPDATE logical_recordings SET title=? WHERE recording_id=?", arguments: ["synthetic-preserved-title", key])
        } }
        let oldRegistration = try #require(try await library.registration(for: OperationID(initialAck.operationID)))
        #expect(try await reuseAcceptanceCounts(library) == [1,1,1])
        let held = fixture.sandbox.appendingPathComponent("synthetic-old-preserved.ogg")
        trace.configure(original: original.location, held: held)
        let (base, requests) = try await reuseAcceptanceSetup(library: library, bytes: bytes, observer: { trace.observe($0, operation: $1) })
        let source = PR46Source(bytes: bytes, traffic: PR46Traffic())
        let settled = AsyncStream<Bool>.makeStream()
        let probe = DownloadPublicationProbe(asynchronous: { phase, context in
            if phase == .queueSettled {
                settled.continuation.yield(context.automaticContinuationPlanned == true)
                settled.continuation.finish()
            }
        })
        let active = DownloadQueue(source: source, directory: directory, publicationProbe: probe,
            managedPolicy: ReuseAcceptancePolicy(base: base, trace: trace))
        queue = active
        let id = try await active.enqueue(requests[0])
        let nextID: UUID? = inject ? try await active.enqueue(requests[1]) : nil
        let events = await active.events(for: id)
        try await active.start(); let report = try await pr46Report(events)
        let continuation = try await pr46Bounded {
            for await value in settled.stream { return value }
            throw PR46SetupFailure.incompleteControl
        }
        let observed = trace.snapshot(), material = try #require(observed.material)
        #expect(material.byteCount == original.byteCount && material.contentDigest == original.contentDigest)
        let ack = try #require(report.registration)
        let observation = try #require(await base.observation(for: ack.attemptID))
        #expect(await source.attempts().count == 1)
        #expect(observed.faults == (inject ? 1 : 0))
        let intentIndex = try #require(observed.events.firstIndex(of: "intentAfter"))
        let materialIndex = try #require(observed.events.firstIndex(of: "completePartBound"))
        #expect(intentIndex < materialIndex)
        #expect(try await library.registration(for: OperationID(initialAck.operationID)) == oldRegistration)
        #expect(try await library.recording(recording)?.registration.title == "synthetic-preserved-title")
        #expect(!FileManager.default.fileExists(atPath: material.destination.path)) // reuse never publishes a new formal name
        if inject {
            #expect(!ack.permitsContinuation && !continuation)
            #expect(try Data(contentsOf: material.partialLocation) == bytes)
            try DownloadOgg.validate(Data(contentsOf: material.partialLocation))
            let waitingID = try #require(nextID)
            #expect(await active.report(for: waitingID) == nil)
            #expect(await active.snapshot().items.first { $0.id == waitingID }?.state == .waiting)
            await #expect(throws: DownloadIssue.busy) { try await active.start() }
            #expect(await source.attempts().count == 1)
        } else {
            #expect(ack.permitsContinuation && continuation && !ack.requiresReview)
            #expect(!FileManager.default.fileExists(atPath: material.partialLocation.path))
            #expect(try Data(contentsOf: original.location) == bytes)
            #expect(!FileManager.default.fileExists(atPath: held.path))
        }
        if boundary == .oldInspection && inject {
            #expect(observed.inspections == 1)
            #expect(observed.events.contains("oldInspectionUnavailable"))
            #expect(!observed.events.contains("receiptBefore"))
            #expect(!observed.events.contains("beforePublication"))
            #expect(observation.receipt == nil && observation.issue == .storageUnavailable)
            #expect(ack.state == .pendingReview)
            #expect(try await library.registration(for: OperationID(ack.operationID)) == nil)
            #expect(try await reuseAcceptanceCounts(library) == [1,1,1])
            #expect(try Data(contentsOf: original.location) == bytes)
        } else {
            let receipt = try #require(observation.receipt)
            guard case .reuseVerifiedOriginal(let oldID, let copy) = receipt.disposition else { throw StoreIssue.operationConflict }
            #expect(oldID == recording && copy.id.rawValue == initialAck.copyID)
            #expect(receipt.part.value == "audio/" + material.partialLocation.lastPathComponent)
            #expect(ack.recordingID == initialAck.recordingID && ack.copyID == initialAck.copyID)
            #expect(ack.state == .registered && ack.requiresReview == inject)
            #expect(observation.resolution?.state == .registered) // finalize failure never rolls back committed reuse
            #expect(try await reuseAcceptanceCounts(library) == [1,1,2])
            let order = observed.events
            let receiptIndex = try #require(order.firstIndex(of: "receiptAfter"))
            let commitIndex = try #require(order.firstIndex(of: "transactionCommitted"))
            let reuseIndex = try #require(order.firstIndex(of: "reuseBeforeDiscard"))
            let unlinkIndex = try #require(order.firstIndex(of: "beforeTemporaryUnlink"))
            let actionIndex = try #require(order.firstIndex(of: inject ? "oldMovedAside" : "oldKeptAtUnlinkBoundary"))
            let returnIndex = try #require(order.firstIndex(of: "unlinkObserverReturned"))
            #expect(receiptIndex < commitIndex && commitIndex < reuseIndex && reuseIndex < unlinkIndex)
            #expect(unlinkIndex < actionIndex && actionIndex < returnIndex)
            if inject {
                // Callback returned; the real original.validate path was entered
                // again and rejected the vanished name BEFORE unlinkOwned.
                #expect(order.dropFirst(returnIndex + 1).contains { $0.hasPrefix("inspection:") })
                #expect(!FileManager.default.fileExists(atPath: original.location.path))
                #expect(try Data(contentsOf: held) == bytes)
            }
        }
        await active.shutdown()
        // Check live-owner teardown cannot later erase the preserved complete part.
        if inject { #expect(try Data(contentsOf: material.partialLocation) == bytes) }
        await library.close()
    } catch {
        if let queue { await queue.shutdown() }
        await library.close(); throw error
    }
}

@Suite(.storeExecutor) struct ManagedReusePreservationAcceptanceTests {
    @Test(arguments: [false, true])
    func ac15OldCopyInspectionUnavailablePreservesCompletePart(inject: Bool) async throws {
        try await exerciseReuseAcceptance(.oldInspection, inject: inject)
    }
    @Test(arguments: [false, true])
    func ac16OriginalInvalidatedAfterReceiptBeforeTemporaryUnlink(inject: Bool) async throws {
        try await exerciseReuseAcceptance(.temporaryUnlink, inject: inject)
    }
}
#endif
