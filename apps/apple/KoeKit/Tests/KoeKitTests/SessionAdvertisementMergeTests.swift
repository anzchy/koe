import Foundation
import Testing
import KoeSession

@Suite struct SessionAdvertisementMergeTests {
    @Test(arguments: [0, 1, 2])
    func optionalFieldsAccumulateWithoutLosingKnownValues(sequence: Int) async throws {
        let full = SessionEvidenceTests.card()
        let empty = AdvertisedCard(id: full.id, name: nil, companyID: nil, manufacturerData: nil)
        let nameOnly = AdvertisedCard(id: full.id, name: full.name, companyID: nil, manufacturerData: nil)
        let companyOnly = AdvertisedCard(id: full.id, name: nil, companyID: full.companyID, manufacturerData: nil)
        let dataOnly = AdvertisedCard(id: full.id, name: nil, companyID: nil, manufacturerData: full.manufacturerData)
        let noName = AdvertisedCard(id: full.id, name: nil, companyID: full.companyID, manufacturerData: full.manufacturerData)
        let events: [AdvertisedCard]
        switch sequence {
        case 0: events = [noName, full, noName, empty]
        case 1: events = [nameOnly, full, nameOnly, empty]
        default: events = [dataOnly, empty, nameOnly, companyOnly, empty]
        }
        let adapter = SessionSyntheticAdapter(scans: [.cards(events)])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        #expect(try await manager.discover() == [full])
        #expect(await manager.status() == .selectionRequired(count: 1))
        // The actual selected candidate must contain the accumulated evidence,
        // rather than returning a merged view but connecting with an old event.
        let ready = try await manager.connect(keys: sessionSyntheticKeys())
        #expect(ready.identity == .verifiedSerial("SYNTHETIC-01"))
        await manager.disconnect()
    }

    @Test func unchangedDuplicatesProduceOneCandidate() async throws {
        let full = SessionEvidenceTests.card()
        let adapter = SessionSyntheticAdapter(scans: [.cards([full, full, full])])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        #expect(try await manager.discover() == [full])
        #expect(await adapter.scanWindows() == [.seconds(15)])
    }

    @Test(arguments: [0, 1, 2, 3, 4])
    func conflictingKnownFieldsNeverBecomeAUsableCandidate(field: Int) async throws {
        let full = SessionEvidenceTests.card()
        var name = full.name, company = full.companyID, payload = full.manufacturerData
        switch field {
        case 0: name = "Get-Other"
        case 1: company = 1
        case 2: payload?[0] ^= 1
        case 3: payload?[10] ^= 1
        default: payload?[0] ^= 1
        }
        let changed = AdvertisedCard(id: full.id, name: name, companyID: company, manufacturerData: payload)
        // Identity evidence in an initially unrecognized event must not be
        // discarded before a later event identifies this id as a candidate.
        let first = field == 4 ? AdvertisedCard(id: full.id, name: nil, companyID: nil, manufacturerData: full.manufacturerData) : full
        let adapter = SessionSyntheticAdapter(scans: [.cards([first, changed])])
        let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
        await #expect(throws: ConnectionIssue.identityConflict) { try await manager.discover() }
        #expect(await manager.status() == .failed(.identityConflict))
        #expect(await adapter.connectCount() == 0)
        await #expect(throws: ConnectionIssue.invalidSelection) { try await manager.connect(keys: nil) }
    }

    @Test func differentIDsRemainSeparateEvenWithComplementaryOrIdenticalFields() async throws {
        let full = SessionEvidenceTests.card()
        let nameOnly = AdvertisedCard(id: full.id, name: full.name, companyID: nil, manufacturerData: nil)
        let other = AdvertisedCard(name: nil, companyID: full.companyID, manufacturerData: full.manufacturerData)
        let sameMetadataOtherID = AdvertisedCard(name: full.name, companyID: full.companyID, manufacturerData: full.manufacturerData)
        for pair in [[nameOnly, other], [full, sameMetadataOtherID]] {
            let adapter = SessionSyntheticAdapter(scans: [.cards(pair)])
            let manager = try SessionCoordinator(adapter: adapter, clock: SessionManualClock())
            #expect(try await manager.discover() == pair)
            #expect(await manager.status() == .selectionRequired(count: 2))
            await #expect(throws: ConnectionIssue.ambiguousCandidates) { try await manager.connect(keys: nil) }
            #expect(await adapter.connectCount() == 0)
        }
    }
}
