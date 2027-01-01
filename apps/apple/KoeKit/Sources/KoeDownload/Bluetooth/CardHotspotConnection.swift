import Foundation
import KoeSession
import KoeTransport

/// The hotspot of the card that was authorized, for one opening.
///
/// It belongs to the session in which the list was checked: once that authorization has
/// ended, also by connecting to the same card again, it cannot be opened any more.
public struct CardHotspotConnection: Sendable {
    public let controller: HotspotController
    /// The session that `WiFiDownloadSource` needs as `hotspotSession`.
    public let session: SessionContext
    private let link: GrantedHotspotLink

    init(access: BluetoothCardAccess, authorization: CardDownloadAuthorization, timing: HotspotTiming) {
        link = GrantedHotspotLink(access: access, authorization: authorization)
        controller = HotspotController(link: link, timing: timing)
        session = authorization.snapshot.session
    }

    /// Closes the Bluetooth connection, so that the list can be read again. Close the
    /// controller first: afterwards nothing can switch this hotspot off.
    public func end() async { await link.end() }
}

/// Connects and authenticates when the controller first listens, which is when it opens.
private actor GrantedHotspotLink: HotspotLink {
    private let access: BluetoothCardAccess
    private let authorization: CardDownloadAuthorization
    private var isUsed = false
    private var isEnded = false
    private var connection: (any BluetoothConnection)?
    private var native: (any HotspotLink)?

    init(access: BluetoothCardAccess, authorization: CardDownloadAuthorization) {
        self.access = access
        self.authorization = authorization
    }

    func replies() async throws -> AsyncThrowingStream<HotspotReply, any Error> {
        guard !isUsed, !isEnded else { throw BluetoothFailure.busy }
        isUsed = true
        let acquired = try await access.acquireHotspot(authorization).connection
        do {
            let native = try await acquired.hotspotLink(), stream = try await native.replies()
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
        await connection.close()
        await access.release(authorization, generation: connection.generation)
    }
}
