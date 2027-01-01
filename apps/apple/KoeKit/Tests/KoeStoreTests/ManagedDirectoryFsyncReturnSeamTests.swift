#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeProtocol
import KoeSession
@testable import KoeDownload
@testable import KoeStore

private struct FsyncSeamDeadline: Error {}
private func fsyncSeamBounded<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask(operation: body)
        // Harness deadline only, never used to orchestrate a race or disk fault.
        group.addTask { try await ContinuousClock().sleep(for: .seconds(5)); throw FsyncSeamDeadline() }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw FsyncSeamDeadline() }
        return value
    }
}
private struct FsyncSeamSnapshot: Sendable {
    let attempts: Int
    let failures: Int
    let partAbsent: Bool
    let formalMatched: Bool
}
private final class FsyncSeamFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var material: DownloadPreparedPublication?
    private var attempts = 0, failures = 0
    private var partAbsent = false, formalMatched = false
    func bind(_ value: DownloadPreparedPublication) { lock.lock(); material = value; lock.unlock() }
    func result() -> Int32? {
        lock.lock(); attempts += 1
        guard failures == 0, let material else { lock.unlock(); return nil }
        var part = stat(), formal = stat()
        let partCode = lstat(material.partialLocation.path, &part), partError = errno
        let formalCode = lstat(material.destination.path, &formal)
        let absent = partCode == -1 && partError == ENOENT
        let matched = formalCode == 0 && formal.st_mode & S_IFMT == S_IFREG && formal.st_uid == geteuid()
            && formal.st_nlink == 1 && UInt64(truncatingIfNeeded: formal.st_dev) == material.device
            && UInt64(formal.st_ino) == material.inode
        guard absent && matched else { lock.unlock(); return nil }
        failures += 1; partAbsent = absent; formalMatched = matched
        lock.unlock()
        errno = EIO
        return -1 // injected fsync CALL-SITE result, not a claimed kernel error
    }
    func snapshot() -> FsyncSeamSnapshot {
        lock.lock(); defer { lock.unlock() }
        return .init(attempts: attempts, failures: failures, partAbsent: partAbsent, formalMatched: formalMatched)
    }
}
private actor FsyncSeamSessions: SessionProviding {
    let context: SessionContext
    init(_ context: SessionContext) { self.context = context }
    func currentSession() -> SessionContext { context }
    func verify(_ candidate: SessionContext) throws { guard candidate == context else { throw SessionFailure.staleSession } }
}
private struct FsyncSeamListing: ListingAdapter {
    let entries: [RecordingEntry]
    func independentCount(_ request: ListingRequest) -> ListingCountReply { .init(request: request, count: entries.count) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        let text: String = request.range.map { index -> String in
            let value = entries[index - 1]
            return "\(index),\(value.originalName),\(value.recordedTime),\(value.byteCount);"
        }.joined()
        return .init(request: request, notifications: [try Frame(command: 0x0043, body: Data(text.utf8)).encoded()])
    }
}
private actor FsyncSeamSource: DownloadSource {
    private let wire: Data
    private var starts = 0
    init(_ bytes: Data) throws {
        let size = UInt32(bytes.count)
        func u32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0*8)) }) }
        wire = try Frame(command: 0x0245, body: u32(size)).encoded()
            + Frame(command: 0x0345, body: u32(size) + bytes).encoded()
            + Frame(command: 0x0445, body: u32(size)).encoded()
    }
    func verify(_ request: DownloadRequest) -> DownloadVerification { .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) -> DownloadTransferStart {
        starts += 1
        let pair = AsyncThrowingStream<DownloadInput, any Error>.makeStream()
        pair.continuation.yield(.bytes(attempt: attempt, wire))
        pair.continuation.yield(.windowEnded(attempt: attempt)); pair.continuation.finish()
        return .init(outcome: .sent, input: pair.stream)
    }
    func end(attempt: UUID) {}
    func count() -> Int { starts }
}
private struct FsyncSeamPolicy: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    let fault: FsyncSeamFailure
    func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        let original = try await base.begin(context)
        let directory = try ManagedPublicationDirectory(existing: context.directory,
            validateIdentity: { try original.directory.validateNow() }, testingFsyncResult: { fault.result() })
        return ManagedDownloadPermit(id: original.id, operationID: original.operationID, context: context,
                                     directory: directory, observer: { boundary, _ in original.observe(boundary) })
    }
    func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        try await base.validateRequest(context, permit: permit)
    }
    func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                 material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        let plan = try await base.prepare(context, permit: permit, material: material)
        fault.bind(material)
        return plan
    }
    func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws {
        try await base.validatePublication(context, permit: permit, plan: plan)
    }
    func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        try await base.commit(context, permit: permit, plan: plan, copy: copy)
    }
    func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        try await base.lookup(context, permit: permit, plan: plan)
    }
}
private func fsyncSeamSetup(_ fixture: C1Fixture, library: KoeLibrary, fault: FsyncSeamFailure) async throws -> (FsyncSeamPolicy, [DownloadRequest]) {
    let context = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-FSYNC-SEAM"),
                                firmware: .init(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let entries = (1...2).map { RecordingEntry(index: String($0), originalName: "synthetic-fsync-\($0)",
                                              recordedTime: "20260101000000", byteCount: UInt64(fixture.bytes.count)) }
    let sessions = FsyncSeamSessions(context), listing = RecordingListing(sessions: sessions, adapter: FsyncSeamListing(entries: entries))
    let snapshot = try await listing.refresh()
    guard snapshot.isDownloadReady else { throw StoreIssue.invalidRequest }
    let selections = [try await listing.prepareSelection(entries[0]), try await listing.prepareSelection(entries[1])]
    let base = DownloadRegistrationPolicy(library: library, selections: selections, sessions: sessions, lists: listing)
    return (FsyncSeamPolicy(base: base, fault: fault), selections.map {
        DownloadRequest(session: $0.session, entry: $0.entry, candidate: $0.candidate, forceDownload: $0.forceDownload)
    })
}
private func fsyncSeamReport(_ stream: AsyncThrowingStream<DownloadEvent, any Error>) async throws -> DownloadReport {
    try await fsyncSeamBounded {
        for try await event in stream { if case .finished(let report) = event { return report } }
        throw DownloadIssue.stateUnknown
    }
}
private final class FsyncSeamCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

@Suite(.storeExecutor) struct ManagedDirectoryFsyncReturnSeamTests {
    @Test func injectedPostUnlinkFsyncFailureAllowsLocalFinalizeRetryWithoutAnotherRequest() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let fault = FsyncSeamFailure(), source = try FsyncSeamSource(fixture.bytes)
        let (policy, requests) = try await fsyncSeamSetup(fixture, library: library, fault: fault)
        let settled = AsyncStream<Void>.makeStream()
        let probe = DownloadPublicationProbe(asynchronous: { phase, _ in
            if phase == .queueSettled { settled.continuation.yield(()); settled.continuation.finish() }
        })
        let queue = DownloadQueue(source: source, directory: try DownloadDirectory(root: LibraryLayout(root: fixture.root).audioDirectory),
                                  publicationProbe: probe, managedPolicy: policy)
        do {
            let first = try await queue.enqueue(requests[0]), second = try await queue.enqueue(requests[1])
            let events = await queue.events(for: first)
            try await queue.start(); let report = try await fsyncSeamReport(events)
            try await fsyncSeamBounded { for await _ in settled.stream { break } }
            let before = fault.snapshot()
            #expect(before.failures == 1 && before.partAbsent && before.formalMatched)
            #expect(report.registration?.state == .registered && report.registration?.requiresReview == true)
            guard case .saved(let physical) = report.download else { throw StoreIssue.invalidCompleteFile }
            #expect(try Data(contentsOf: physical.location) == fixture.bytes)
            #expect(await source.count() == 1)
            let repaired = try await queue.reconcileManaged(first)
            let after = fault.snapshot()
            // Independent required behavior: retry must synchronize the retained
            // formal result rather than demand the successfully removed part.
            #expect(repaired.permitsContinuation)
            #expect(after.attempts > before.attempts)
            #expect(after.failures == 1)
            #expect(try Data(contentsOf: physical.location) == fixture.bytes)
            #expect(await source.count() == 1)
            #expect(await queue.report(for: second) == nil)
            #expect(await queue.report(for: first)?.registration?.permitsContinuation == true)
            await queue.shutdown(); await library.close()
        } catch { await queue.shutdown(); await library.close(); throw error }
    }

    @Test func noHookSynchronizeUsesRealOwnedDirectoryAndKeepsItValid() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koe-real-fsync-seam-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try ManagedPublicationDirectory(existing: root, validateIdentity: {})
        try directory.synchronize(); try directory.validateNow()
        #expect(FileManager.default.fileExists(atPath: root.path))
    }

    @Test func syscallSeamCannotFabricateSuccessfulDurability() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koe-invalid-fsync-seam-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try ManagedPublicationDirectory(existing: root, validateIdentity: {}, testingFsyncResult: { 0 })
        #expect(throws: DownloadIssue.storageFailure) { try directory.synchronize() }
    }

    @Test func rootPermissionFailureStillPrecedesInjectedSyscall() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koe-guarded-fsync-seam-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { _ = chmod(root.path, 0o700); try? FileManager.default.removeItem(at: root) }
        let calls = FsyncSeamCounter()
        let directory = try ManagedPublicationDirectory(existing: root, validateIdentity: {}, testingFsyncResult: {
            calls.increment(); errno = EIO; return -1
        })
        guard chmod(root.path, 0o500) == 0 else { throw DownloadIssue.storageFailure }
        #expect(throws: DownloadIssue.storageFailure) { try directory.synchronize() }
        #expect(calls.count() == 0)
    }
}
#endif
