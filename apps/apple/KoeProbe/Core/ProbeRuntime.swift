import Foundation
import KoeSession
import KoeTransport

public actor ProbeRuntime {
    public let sessions: SessionCoordinator
    public let listing: RecordingListing
    private let credentials: ProbeCredentials
    private var observation: Task<Void, Never>?
    private var observing = false
    private var connecting = false
    private var connectIntent: UUID?
    private var cleanupCount = 0
    private var pendingTerminalCheck = false
    public init(radio: any BluetoothRadio, credentials: ProbeCredentials = ProbeCredentials()) throws {
        let adapter = ProbeConnectionAdapter(radio: radio, credentials: credentials)
        let sessions = try SessionCoordinator(adapter: adapter)
        self.credentials = credentials; self.sessions = sessions
        // A page includes a fresh 30s connection guard, 10s authentication guard
        // and a 3s full response window. This is a fault guard, NOT a longer scan.
        listing = RecordingListing(sessions: sessions, adapter: ProbeListingAdapter(sessions: sessions, connections: adapter),
                                   configuration: ListingConfiguration(responseTimeout: .seconds(60)))
    }
    deinit { observation?.cancel() }
    private func observeSession() async {
        guard !observing else { return }; observing = true
        let stream = await sessions.states()
        observation = Task { [weak self] in
            for await state in stream {
                if Task.isCancelled { break }
                switch state {
                case .failed, .disconnected: await self?.clearEndedCredentials()
                default: break
                }
            }
        }
    }
    private func clearEndedCredentials() async {
        if connecting { pendingTerminalCheck = true; return }
        guard cleanupCount == 0 else { return }
        cleanupCount += 1; defer { cleanupCount -= 1 }
        // A buffered failure from an old connection must not clear a new ready
        // session. No new installation can start while this check/clear awaits.
        switch await sessions.status() {
        case .failed, .disconnected: await credentials.clear()
        default: break
        }
    }
    public func discover() async throws -> [AdvertisedCard] {
        await observeSession(); return try await sessions.discover()
    }
    public func connect(_ id: UUID, device: String, transport: String) async throws {
        guard !connecting, cleanupCount == 0 else { throw ConnectionIssue.busy }
        let intent = UUID(); connectIntent = intent; connecting = true
        defer {
            if connectIntent == intent { connectIntent = nil }
            connecting = false
            if pendingTerminalCheck {
                pendingTerminalCheck = false
                Task { await self.clearEndedCredentials() }
            }
        }
        do {
            await observeSession()
            try Task.checkCancellation()
            try await credentials.install(device: device, transport: transport)
            try Task.checkCancellation()
            guard connectIntent == intent else { throw ConnectionIssue.cancelled }
            _ = try await sessions.connect(to: id, keys: credentials.keys())
        } catch { await credentials.clear(); throw error }
    }
    public func refresh() async throws -> ListingReadResult { try await listing.refresh() }
    public func disconnect() async {
        connectIntent = nil; cleanupCount += 1; defer { cleanupCount -= 1 }
        await listing.invalidate(); await sessions.disconnect(); await credentials.clear()
    }
}
