#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

private let c7OpenControls: [(C7LedgerFault, StoreIssue?)] = [
    (.valid, nil), (.otherOwner, .operationConflict), (.noSequence, .storageUnavailable)]
private let c7InspectControls: [(C7LedgerFault, LibraryCondition)] = [
    (.valid, .ready), (.otherOwner, .unrecognizedSchema), (.noSequence, .unrecognizedSchema),
    (.noChecksum, .unrecognizedSchema), (.noOwner, .unrecognizedSchema)]

// A library whose migration table has the wrong shape or value types must be
// refused by the public entry points, not end the process that opened it.
// Serialized: a child process stops after the first test it enters.
@Suite(.serialized, .storeExecutor) struct C7HeaderRefusalTests {
    // Controls: the same child and request reach both public entries and return
    // a real answer, for a valid library and for faults already refused.
    @Test(arguments: c7OpenControls)
    func openAnswersForValidAndAlreadyRefusedLedgers(fault: C7LedgerFault, issue: StoreIssue?) async throws {
        await C7HeaderChild.performIfRequested()
        let fixture = try await fault.library()
        let before = try C7Untouched(fixture)
        let outcome = try await C7HeaderChild.run(.open, fixture)
        #expect(outcome.reachedEntry)
        #expect(outcome.ending == .exited(issue == nil ? C7HeaderChild.opened : C7HeaderChild.refused))
        #expect(outcome.reply == C7HeaderChild.Reply(issue: issue))
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }
    @Test(arguments: c7InspectControls)
    func inspectAnswersForValidAndAlreadyRefusedLedgers(fault: C7LedgerFault, condition: LibraryCondition) async throws {
        await C7HeaderChild.performIfRequested()
        let fixture = try await fault.library()
        let before = try C7Untouched(fixture)
        let outcome = try await C7HeaderChild.run(.inspect, fixture)
        #expect(outcome.reachedEntry)
        #expect(outcome.ending == .exited(C7HeaderChild.inspected))
        #expect(outcome.reply == C7HeaderChild.Reply(condition: condition, writable: condition == .ready))
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }

    @Test(arguments: [C7LedgerFault.noChecksum, .noOwner, .identifierBytes, .ownerBytes, .checksumBytes, .sequenceText])
    func openRefusesAMalformedLedgerWithoutCrashing(fault: C7LedgerFault) async throws {
        await C7HeaderChild.performIfRequested()
        let fixture = try await fault.library()
        let before = try C7Untouched(fixture)
        let outcome = try await C7HeaderChild.run(.open, fixture)
        #expect(outcome.reachedEntry)
        #expect(outcome.ending == .exited(C7HeaderChild.refused))
        // Either existing refusal for a bad ledger is fine; "newer version" is
        // not, because it would tell the user to update the application.
        let controlled = [StoreIssue.storageUnavailable, .operationConflict].contains { $0 == outcome.reply?.issue }
        #expect(controlled)
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }
    @Test(arguments: [C7LedgerFault.identifierBytes, .ownerBytes, .checksumBytes, .sequenceText])
    func inspectReportsAMalformedLedgerWithoutCrashing(fault: C7LedgerFault) async throws {
        await C7HeaderChild.performIfRequested()
        let fixture = try await fault.library()
        let before = try C7Untouched(fixture)
        let outcome = try await C7HeaderChild.run(.inspect, fixture)
        #expect(outcome.reachedEntry)
        #expect(outcome.ending == .exited(C7HeaderChild.inspected))
        #expect(outcome.reply == C7HeaderChild.Reply(condition: .unrecognizedSchema, writable: false))
        let after = try C7Untouched(fixture)
        #expect(after == before)
    }
}
#endif
