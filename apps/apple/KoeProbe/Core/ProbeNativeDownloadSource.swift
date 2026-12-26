import Foundation
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload

public enum ProbeNativeDownloadFailure: Error, Equatable, Sendable {
    case authorizationRequired, incompleteList, invalidTarget, outputNotConfirmed, revoked, busy, staleAttempt, identityChanged, notSupported
}
struct ProbeNativeDownloadKey: Hashable, Sendable {
    let name: String
    let time: String
    let size: UInt64
    init(_ entry: RecordingEntry) throws {
        let wire = try Frame(command: 0x43, body: Data("1,\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);".utf8)).encoded()
        guard let row = try ListResponse.decode(notifications: [wire], independentCount: 1).first else { throw ProbeNativeDownloadFailure.invalidTarget }
        name = row.originalName; time = row.recordedTime; size = row.byteCount
    }
}
public struct ProbeNativeDownloadAuthorization: Sendable {
    public let id = UUID()
    public let snapshot: ListSnapshot
    public let targets: [RecordingEntry]
    public let outputDirectory: URL
    public init(snapshot: ListSnapshot, targets: [RecordingEntry], outputDirectory: URL,
                confirmedTargets: Bool, confirmedOutput: Bool) throws {
        guard confirmedTargets else { throw ProbeNativeDownloadFailure.authorizationRequired }
        guard confirmedOutput, outputDirectory.isFileURL, !outputDirectory.path.isEmpty else { throw ProbeNativeDownloadFailure.outputNotConfirmed }
        guard snapshot.completeness == .complete, let count = snapshot.independentCount,
              (1...ReceiveLimits.maximumListCount).contains(count), count == snapshot.entries.count,
              snapshot.coveredRanges.count <= count,
              snapshot.coveredRanges.allSatisfy({ $0.lowerBound >= 1 && $0.upperBound <= count && $0.count <= 5 }),
              Set(snapshot.coveredRanges.flatMap(Array.init)) == Set(1...count),
              case .verifiedSerial(let serial) = snapshot.session.identity, !serial.isEmpty,
              snapshot.session.firmware.advertisementVersion == "0.2.5", snapshot.session.firmware.deviceInformationVersion == "0.2.5" else { throw ProbeNativeDownloadFailure.incompleteList }
        let all = try snapshot.entries.map(ProbeNativeDownloadKey.init)
        let selected = try targets.map(ProbeNativeDownloadKey.init)
        guard !selected.isEmpty, Set(all.map(\.name)).count == all.count, Set(selected).count == selected.count,
              selected.allSatisfy({ all.contains($0) }) else { throw ProbeNativeDownloadFailure.invalidTarget }
        self.snapshot = snapshot; self.targets = targets; self.outputDirectory = outputDirectory.standardizedFileURL
    }
    func allows(_ request: DownloadRequest) -> Bool {
        guard request.session.identity == snapshot.session.identity, request.session.firmware == snapshot.session.firmware, let key = try? ProbeNativeDownloadKey(request.entry) else { return false }
        return targets.contains { (try? ProbeNativeDownloadKey($0)) == key }
    }
}
public struct ProbeNativeDownloadLease: Sendable {
    public let connection: any BluetoothConnection
    public let session: SessionContext
    public init(connection: any BluetoothConnection, session: SessionContext) { self.connection = connection; self.session = session }
}
public protocol ProbeNativeDownloadConnecting: Sendable {
    func validate(_ authorization: ProbeNativeDownloadAuthorization, session: SessionContext) async throws
    func acquire(_ authorization: ProbeNativeDownloadAuthorization, attempt: UUID) async throws -> ProbeNativeDownloadLease
    func release(_ authorization: ProbeNativeDownloadAuthorization, generation: UUID) async
}

public actor ProbeNativeDownloadSource: DownloadSource, ProbeCommandTimingProviding {
    public let authorization: ProbeNativeDownloadAuthorization
    private let connector: any ProbeNativeDownloadConnecting
    private let timings: ProbeTimingRecorder?
    private var submissions: [UUID: Duration] = [:]
    public func commandSubmissionTime(for attempt: UUID) -> Duration? { submissions[attempt] }
    private func didSubmit(_ attempt: UUID, at moment: ContinuousClock.Instant) async {
        guard let timings, active == attempt else { return }
        if let value = await timings.submissionTime(at: moment) { submissions[attempt] = value }
    }
    private var active: UUID?
    private var used: Set<UUID> = []
    private var lease: ProbeNativeDownloadLease?
    private var opening = false
    private var ending = false
    private var cleaning = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reader: Task<Void, Never>?
    private var output: AsyncThrowingStream<DownloadInput, Error>.Continuation?
    public init(authorization: ProbeNativeDownloadAuthorization, connector: any ProbeNativeDownloadConnecting, timings: ProbeTimingRecorder? = nil) {
        self.authorization = authorization; self.connector = connector; self.timings = timings
    }
    public func verify(_ request: DownloadRequest) async -> DownloadVerification {
        guard authorization.allows(request) else { return .changed }
        do { try await connector.validate(authorization, session: request.session); return .unchanged } catch { return .changed }
    }
    public func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        guard active == nil, !opening, !cleaning else { throw ProbeNativeDownloadFailure.busy }
        guard authorization.allows(request) else { throw ProbeNativeDownloadFailure.invalidTarget }
        guard !used.contains(attempt) else { throw ProbeNativeDownloadFailure.staleAttempt }
        used.insert(attempt); active = attempt; opening = true; ending = false
        do {
            try Task.checkCancellation()
            try await connector.validate(authorization, session: request.session)
            let acquired = try await connector.acquire(authorization, attempt: attempt)
            lease = acquired
            guard active == attempt, !ending else { throw CancellationError() }
            guard acquired.session.identity == authorization.snapshot.session.identity,
                  acquired.session.firmware == authorization.snapshot.session.firmware,
                  case .verifiedSerial(let serial) = acquired.session.identity else { throw ProbeNativeDownloadFailure.identityChanged }
            try await connector.validate(authorization, session: request.session)
            try Task.checkCancellation()
            guard !ending else { throw CancellationError() }
            let command = try BluetoothDownloadRequest(generation: acquired.connection.generation, attempt: attempt,
                verifiedSerial: serial, originalName: request.entry.originalName, byteCount: request.entry.byteCount)
            let start = try await acquired.connection.download(command, onSubmitted: { [weak self] moment in await self?.didSubmit(attempt, at: moment) })
            guard !ending, active == attempt else { throw CancellationError() }
            let pair = AsyncThrowingStream<DownloadInput, Error>.makeStream()
            output = pair.continuation; opening = false
            let generation = acquired.connection.generation
            reader = Task {
                do {
                    var ended = false
                    for try await event in start.events {
                        try Task.checkCancellation()
                        switch event {
                        case .packet(let epoch, let binding, let bytes):
                            guard epoch == generation, binding == attempt, !ended else { throw BluetoothFailure.staleGeneration }
                            pair.continuation.yield(.bytes(attempt: attempt, bytes))
                        case .windowEnded(let epoch, let binding):
                            guard epoch == generation, binding == attempt, !ended else { throw BluetoothFailure.staleGeneration }
                            ended = true; pair.continuation.yield(.windowEnded(attempt: attempt))
                        }
                    }
                    guard ended else { throw BluetoothFailure.incompleteWindow }
                    pair.continuation.finish()
                } catch { pair.continuation.finish(throwing: error) }
            }
            return DownloadTransferStart(outcome: start.outcome, input: pair.stream)
        } catch {
            opening = false; await clean(attempt)
            throw error
        }
    }
    public func end(attempt: UUID) async {
        guard active == attempt else { return }
        ending = true; reader?.cancel(); output?.finish(throwing: CancellationError())
        if opening || cleaning { await withCheckedContinuation { waiters.append($0) }; return }
        await clean(attempt)
    }
    private func clean(_ attempt: UUID) async {
        guard active == attempt else { return }
        if cleaning { await withCheckedContinuation { waiters.append($0) }; return }
        cleaning = true
        reader?.cancel(); reader = nil; output?.finish(); output = nil
        let owned = lease; lease = nil
        if let owned {
            await owned.connection.close()
            await connector.release(authorization, generation: owned.connection.generation)
        }
        active = nil; opening = false; ending = false; cleaning = false
        let pending = waiters; waiters.removeAll(); for waiter in pending { waiter.resume() }
    }
}
