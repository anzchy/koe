import Foundation
import Testing
import KoeSession
import KoeTransport

@Suite struct SessionCoordinatorTests {
    @Test func explicitSelectionAuthenticatesNormal025AndProvidesBoundSession() async throws {
        let card = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([card])])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        #expect(try await manager.discover() == [card])
        let session = try await manager.connect(to: card.id, keys: sessionSyntheticKeys())
        #expect(session.identity == .verifiedSerial("SYNTHETIC-01"))
        #expect(try await manager.currentSession() == session)
        #expect(await manager.status() == .ready)
        try await manager.verify(session)
        let link = try #require(await adapter.allLinks().first)
        let writes = await link.logicalAuthenticationWrites()
        #expect(writes.map { $0.first! } == [1,2,0x42,0x43])
        #expect(writes[3][2..<14] == Data([0xd2,0x03,0xdf,0x8b,0xa3,0x49,0x06,0xbc,0x64,0xfc,0x51,0x83]))
    }
}
