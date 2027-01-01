import Foundation
@_spi(CardAccess) import KoeSession
import KoeTransport
import os

/// The hotspot of the card that was authorized, for one opening.
///
/// It belongs to the session in which the list was checked: once that authorization has
/// ended, also by connecting to the same card again, it cannot be opened any more.
public struct CardHotspotConnection: Sendable {
    public let controller: HotspotController
    /// The session that `WiFiDownloadSource` needs as `hotspotSession`.
    public let session: SessionContext
    private let link: GrantedHotspotLink
    private let isGivenUp = OSAllocatedUnfairLock(initialState: false)

    init(access: BluetoothCardAccess, authorization: CardDownloadAuthorization, timing: HotspotTiming) {
        link = GrantedHotspotLink(access: access, authorization: authorization, limit: timing.end)
        controller = HotspotController(link: link, timing: timing)
        session = authorization.snapshot.session
    }

    /// Whether this connection was given up with `end()` or has ended by itself. No command
    /// can reach the card over it any more. Answered at once.
    public var isGone: Bool { isGivenUp.withLock { $0 } || controller.isLinkLost }

    /// Closes the Bluetooth connection, so that the list can be read again. Close the
    /// controller first: afterwards nothing can switch this hotspot off.
    ///
    /// Returns within `HotspotTiming.end`. If Bluetooth has not let go by then, closing goes
    /// on by itself, and until it is done reading the list is refused as busy.
    public func end() async {
        isGivenUp.withLock { $0 = true }
        await link.end()
    }
}

/// Connects and authenticates when the controller first listens, which is when it opens.
private actor GrantedHotspotLink: HotspotLink {
    private let access: BluetoothCardAccess
    private let authorization: CardDownloadAuthorization
    private let limit: Duration
    private var isUsed = false
    private var isEnded = false
    private var connection: (any BluetoothConnection)?
    private var native: (any HotspotLink)?

    init(access: BluetoothCardAccess, authorization: CardDownloadAuthorization, limit: Duration) {
        self.access = access
        self.authorization = authorization
        self.limit = limit
    }

    func replies() async throws -> AsyncThrowingStream<HotspotReply, any Error> {
        guard !isUsed, !isEnded else { throw BluetoothFailure.busy }
        isUsed = true
        let acquired = try await access.acquireHotspot(authorization).connection
        do {
            let native = try await cardDeadline(.seconds(10)) { try await acquired.hotspotLink() }
            let stream = try await native.replies()
            guard !isEnded else { throw CancellationError() }
            connection = acquired
            self.native = native
            return stream
        } catch {
            await close(acquired)
            throw error
        }
    }

    func write(command: UInt16, body: Data, submission: UUID) async throws -> SendOutcome {
        guard let native else { throw BluetoothFailure.disconnected }
        return try await native.write(command: command, body: body, submission: submission)
    }

    func end() async {
        isEnded = true
        native = nil
        guard let connection else { return }
        self.connection = nil
        await close(connection)
    }

    private func close(_ connection: any BluetoothConnection) async {
        let access = access, authorization = authorization, limit = limit
        let closing = Task {
            await connection.close()
            await access.release(authorization, generation: connection.generation)
        }
        // In a task of its own: a cancelled caller waits as well.
        _ = await Task { try await cardDeadline(limit) { await closing.value } }.result
    }
}
