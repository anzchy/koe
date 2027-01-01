import Foundation
import KoeProtocol
@_spi(CardAccess) import KoeSession
import KoeTransport

@_spi(CardAccess) public struct CardDownloadLease: Sendable {
    public let connection: any BluetoothConnection
    public let session: SessionContext
    public init(connection: any BluetoothConnection, session: SessionContext) { self.connection = connection; self.session = session }
}
@_spi(CardAccess) public protocol CardDownloadConnecting: Sendable {
    func validate(_ authorization: CardDownloadAuthorization, session: SessionContext) async throws
    func acquire(_ authorization: CardDownloadAuthorization, attempt: UUID) async throws -> CardDownloadLease
    func release(_ authorization: CardDownloadAuthorization, generation: UUID) async
}

// One transfer at a time, each on its own freshly authenticated connection. The
// attempt and physical generation are checked before any byte is passed on.
@_spi(CardAccess) public actor CardDownloadSource: DownloadSource {
    private let authorization: CardDownloadAuthorization
    private let connector: any CardDownloadConnecting
    private let observer: (any CardAccessObserver)?
    private func didSubmit(_ attempt: UUID, at moment: ContinuousClock.Instant) async {
        guard active == attempt else { return }
        await observer?.submitted(attempt: attempt, at: moment)
    }
    private var active: UUID?
    private var used: Set<UUID> = []
    private var lease: CardDownloadLease?
    private var opening = false
    private var ending = false
    private var cleaning = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reader: Task<Void, Never>?
    private var output: AsyncThrowingStream<DownloadInput, Error>.Continuation?
    public init(authorization: CardDownloadAuthorization, connector: any CardDownloadConnecting, observer: (any CardAccessObserver)?) {
        self.authorization = authorization; self.connector = connector; self.observer = observer
    }
    public func verify(_ request: DownloadRequest) async -> DownloadVerification {
        guard authorization.allows(request) else { return .changed }
        do { try await connector.validate(authorization, session: request.session); return .unchanged } catch { return .changed }
    }
    public func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        guard active == nil, !opening, !cleaning else { throw CardDownloadFailure.busy }
        guard authorization.allows(request) else { throw CardDownloadFailure.invalidTarget }
        guard !used.contains(attempt) else { throw CardDownloadFailure.staleAttempt }
        used.insert(attempt); active = attempt; opening = true; ending = false
        do {
            try Task.checkCancellation()
            try await connector.validate(authorization, session: request.session)
            let acquired = try await connector.acquire(authorization, attempt: attempt)
            lease = acquired
            guard active == attempt, !ending else { throw CancellationError() }
            guard acquired.session.identity == authorization.snapshot.session.identity,
                  acquired.session.firmware == authorization.snapshot.session.firmware,
                  case .verifiedSerial(let serial) = acquired.session.identity else { throw CardDownloadFailure.identityChanged }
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
