import Foundation
import KoeProtocol
import KoeSession
import KoeDownload

// Each seam has independent inputs: no stub here constructs another subsystem.
public actor SessionStub: SessionProviding {
    private var context: SessionContext?
    public init(context: SessionContext?) { self.context = context }
    public func replace(with context: SessionContext?) { self.context = context }
    public func currentSession() throws -> SessionContext {
        guard let context else { throw SessionFailure.unavailable }
        return context
    }
    public func verify(_ expected: SessionContext) throws {
        let current = try currentSession()
        guard current.identity == expected.identity else { throw SessionFailure.identityChanged }
        guard current.generation == expected.generation, current.firmware == expected.firmware else {
            throw SessionFailure.staleSession
        }
    }
}

public actor ListStub: ListProviding {
    private var value: ListSnapshot
    private let match: CandidateMatch
    public init(snapshot: ListSnapshot, candidate: CandidateMatch = .none) {
        self.value = snapshot; self.match = candidate
    }
    public func replace(with snapshot: ListSnapshot) { value = snapshot }
    public func snapshot() -> ListSnapshot { value }
    public func revalidate(_ expected: ListSnapshot) throws -> ListSnapshot {
        guard value.session.identity == expected.session.identity else { throw SessionFailure.identityChanged }
        guard value.session == expected.session else { throw SessionFailure.staleSession }
        guard value.completeness == .complete, value.independentCount == value.entries.count else {
            throw SessionFailure.incompleteSnapshot
        }
        guard value == expected else { throw SessionFailure.listChanged }
        return value
    }
    public func candidate(for entry: RecordingEntry) -> CandidateMatch { match }
}

public actor DownloadStub: DownloadProviding {
    private let script: [DownloadEvent]
    public init(script: [DownloadEvent]) { self.script = script }
    public func events(for request: DownloadRequest) -> AsyncThrowingStream<DownloadEvent, Error> {
        AsyncThrowingStream { continuation in
            for event in script { continuation.yield(event) }
            continuation.finish()
        }
    }
    public func cancel() {}
}

public actor StorageStub: CopyStorage {
    private let inspection: CopyInspection
    private let shouldFail: Bool
    private var saved: [LocalCopy] = []
    public init(inspection: CopyInspection = .missing, shouldFail: Bool = false) {
        self.inspection = inspection; self.shouldFail = shouldFail
    }
    public func inspect(_ candidate: CandidateCopy) -> CopyInspection { inspection }
    public func preserve(_ copy: LocalCopy, disposition: CopyDisposition) throws {
        if shouldFail { throw DownloadFailure.storageFailure }
        saved.append(copy)
    }
    public func preservedCopies() -> [LocalCopy] { saved }
}

public actor ManualDownloadClock: DownloadTimeSource {
    private var value: Duration = .zero
    public init() {}
    public func advance(by duration: Duration) { value += duration }
    public func elapsed() -> Duration { value }
}
