import Foundation
import KoeSession
import KoeTransport

public actor ProbeRuntime {
    public let sessions: SessionCoordinator
    public let listing: RecordingListing
    private let credentials: ProbeCredentials
    public init(radio: any BluetoothRadio) throws {
        let credentials = ProbeCredentials()
        let adapter = ProbeConnectionAdapter(radio: radio, credentials: credentials)
        let sessions = try SessionCoordinator(adapter: adapter)
        self.credentials = credentials; self.sessions = sessions
        // A page includes a fresh 30s connection guard, 10s authentication guard
        // and a 3s full response window. This is a fault guard, NOT a longer scan.
        listing = RecordingListing(sessions: sessions, adapter: ProbeListingAdapter(sessions: sessions, connections: adapter),
                                   configuration: ListingConfiguration(responseTimeout: .seconds(60)))
    }
    public func discover() async throws -> [AdvertisedCard] { try await sessions.discover() }
    public func connect(_ id: UUID, device: String, transport: String) async throws {
        try await credentials.install(device: device, transport: transport)
        _ = try await sessions.connect(to: id, keys: credentials.keys())
    }
    public func refresh() async throws -> ListingReadResult { try await listing.refresh() }
    public func disconnect() async {
        await listing.invalidate(); await sessions.disconnect(); await credentials.clear()
    }
}
