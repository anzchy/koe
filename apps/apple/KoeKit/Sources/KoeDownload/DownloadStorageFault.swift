import Foundation
import Darwin

// Where one download attempt's LOCAL storage work stopped. Stages and causes are
// a closed whitelist: no path, file name, serial or underlying error text.
public enum DownloadStorageStage: String, Codable, CaseIterable, Equatable, Sendable {
    case libraryPreflight, capacityPreflight, partCreate, partWrite, partSync
    case publicationReceipt, publication, directorySync, registration, temporaryCleanup
}
// `unclassified` means the failing layer did not expose a reliable reason. It is
// never upgraded to a guess such as "disk full".
public enum DownloadStorageFaultCause: String, Codable, Equatable, Sendable {
    case insufficientSpace, accessDenied, locationUnavailable, ioFailure, unclassified
    static func classify(_ error: any Error) -> Self {
        var current: NSError? = error as NSError
        for _ in 0..<4 { // bounded walk through Foundation's wrapped system error
            guard let value = current else { break }
            if value.domain == NSPOSIXErrorDomain { return classify(code: Int32(truncatingIfNeeded: value.code)) }
            if value.domain == NSCocoaErrorDomain, value.code == NSFileWriteOutOfSpaceError { return .insufficientSpace }
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return .unclassified
    }
    static func classify(code: Int32) -> Self {
        switch code {
        case ENOSPC, EDQUOT: return .insufficientSpace
        case EACCES, EPERM, EROFS: return .accessDenied
        case ENOENT, ENOTDIR, ELOOP, ENXIO, ENODEV: return .locationUnavailable
        case EIO: return .ioFailure
        default: return .unclassified
        }
    }
}
// Space to keep free beyond the audio itself for one download's library writes.
// An engineering allowance, not a capacity guarantee. For the first download of a
// new library, 122,880 bytes was the largest growth seen at discrete observation
// points (state files, APFS, 4 KiB pages): a lower bound of the real peak, which
// was not measured. Stored evidence may be much larger than that sample, and
// other writers can still consume the space after any check.
public enum DownloadStorageAllowance { public static let stateWriteBytes: UInt64 = 1_048_576 }

// Lets another module's closed error type say whether it is about storage at all.
// nil: a refusal for another reason (stale selection, conflict, cancellation).
public protocol DownloadStorageFaultClassifying: Error { var storageFaultCause: DownloadStorageFaultCause? { get } }
extension DownloadIssue: DownloadStorageFaultClassifying {
    public var storageFaultCause: DownloadStorageFaultCause? { self == .storageFailure ? .unclassified : nil }
}
public struct DownloadStorageFaultRecord: Codable, Equatable, Sendable {
    public let attemptID: UUID? // nil only for a P1 queue without a managed policy
    public let stage: DownloadStorageStage
    public let cause: DownloadStorageFaultCause
    public let injected: Bool // synthetic test fault, never evidence of a real disk condition
    public init(attemptID: UUID?, stage: DownloadStorageStage, cause: DownloadStorageFaultCause, injected: Bool) {
        self.attemptID = attemptID; self.stage = stage; self.cause = cause; self.injected = injected
    }
}

// Passive diagnostics for one serial queue. It never decides retention, retry or
// cancellation; without a recorder every existing path behaves exactly as before.
public final class DownloadStorageFaultRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var attempt: UUID?
    private var values: [DownloadStorageFaultRecord] = []
    public init() {}
    public func records() -> [DownloadStorageFaultRecord] { lock.lock(); defer { lock.unlock() }; return values }
    func record(_ stage: DownloadStorageStage, error: any Error) {
        if error is CancellationError { return }
        if let known = error as? any DownloadStorageFaultClassifying {
            if let cause = known.storageFaultCause { record(stage, cause: cause) }
        } else { record(stage, cause: .classify(error)) }
    }
    // The first fault of an attempt is where it really stopped; later entries
    // are consequences (for example a failed lookup after a failed commit).
    public func firstFault(for attempt: UUID) -> DownloadStorageFaultRecord? { records().first { $0.attemptID == attempt } }
    func bind(_ attempt: UUID) { lock.lock(); self.attempt = attempt; lock.unlock() }
    func record(_ stage: DownloadStorageStage, cause: DownloadStorageFaultCause, injected: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        values.append(.init(attemptID: attempt, stage: stage, cause: cause, injected: injected))
    }
}

// What THIS attempt left on disk. It says nothing about older copies, which a
// failed attempt never changes, and it never calls an unpublished file a copy.
public enum DownloadAttemptCopyFact: String, Codable, Equatable, Sendable {
    case noneFromThisAttempt
    case completeUnpublished          // retained for review, not a formal copy
    case savedRegistrationUnconfirmed // formal copy exists; library entry not confirmed
    case savedRegistered
    case savedWithoutLibrary          // P1 queue with no library attached
}
extension DownloadReport {
    public var attemptCopyFact: DownloadAttemptCopyFact {
        switch download {
        case .saved:
            guard let registration else { return .savedWithoutLibrary }
            return registration.state == .registered ? .savedRegistered : .savedRegistrationUnconfirmed
        case .failed, .cancelled:
            // The queue only attaches a registration to an unsaved report after a
            // complete, validated temporary file came under managed ownership.
            return registration == nil ? .noneFromThisAttempt : .completeUnpublished
        }
    }
}

// Decorator: decisions of the wrapped policy pass through unchanged and the durable
// step that refused is noted. A storage refusal in the library's own error type is
// rethrown as `.storageFailure`; the queue would otherwise label an unknown error
// type "invalid content" or "interrupted". Every other error stays as thrown.
public struct DownloadStorageFaultPolicy: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    private let base: any ManagedDownloadPolicy
    private let recorder: DownloadStorageFaultRecorder
    public init(base: any ManagedDownloadPolicy, recorder: DownloadStorageFaultRecorder) { self.base = base; self.recorder = recorder }
    private func trace<Value>(_ context: ManagedDownloadContext, _ stage: DownloadStorageStage,
                              _ body: () async throws -> Value) async throws -> Value {
        recorder.bind(context.attemptID)
        do { return try await body() }
        catch { recorder.record(stage, error: error); throw Self.reported(error) }
    }
    private static func reported(_ error: any Error) -> any Error {
        (error as? any DownloadStorageFaultClassifying)?.storageFaultCause == nil ? error : DownloadIssue.storageFailure
    }
    // Before the request only the directory/capacity check throws DownloadIssue;
    // library, identity and intent refusals arrive as the library's own error.
    private func preflight<Value>(_ context: ManagedDownloadContext, _ body: () async throws -> Value) async throws -> Value {
        recorder.bind(context.attemptID)
        do { return try await body() }
        catch {
            if error as? DownloadIssue == .storageFailure { recorder.record(.capacityPreflight, cause: capacityCause(context)) }
            else { recorder.record(.libraryPreflight, error: error) }
            throw Self.reported(error)
        }
    }
    // Space is named only when the volume independently shows it cannot hold the
    // file itself; a permission or identity refusal must not be called "full".
    private func capacityCause(_ context: ManagedDownloadContext) -> DownloadStorageFaultCause {
        var info = statfs()
        guard statfs(context.directory.path, &info) == 0 else { return .classify(code: errno) }
        let (available, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return !overflow && available < context.request.entry.byteCount ? .insufficientSpace : .unclassified
    }
    public func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit {
        try await preflight(context) { try await base.begin(context) }
    }
    public func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        try await preflight(context) { try await base.validateRequest(context, permit: permit) }
    }
    public func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        try await trace(context, .publicationReceipt) { try await base.prepare(context, permit: permit, material: material) }
    }
    public func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws {
        try await trace(context, .publication) { try await base.validatePublication(context, permit: permit, plan: plan) }
    }
    public func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan, copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        let result = try await trace(context, .registration) { try await base.commit(context, permit: permit, plan: plan, copy: copy) }
        if result.state != .registered { recorder.record(.registration, cause: .unclassified) }
        return result
    }
    public func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        recorder.bind(context.attemptID)
        return try await base.lookup(context, permit: permit, plan: plan)
    }
    public func releaseResources(_ context: ManagedDownloadContext) async {
        if let lifecycle = base as? any ManagedDownloadResourceReleasing { await lifecycle.releaseResources(context) }
    }
}
