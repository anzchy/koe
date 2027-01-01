#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeStore

@Suite(.serialized, .storeExecutor) struct C4ColdAuthorizationProcessTests {
    private func request(_ fixture: C4ProcessFixture, previous: UUID,
                         action: C4ColdProcessRequest.Action = .retry) -> C4ColdProcessRequest {
        .init(schema: 1, action: action, root: fixture.root, batch: fixture.batchID,
              stable: fixture.itemIDs[1], previous: AttemptID(previous), reply: "cold-reply-" + UUID().uuidString + ".json")
    }
    private func history(_ fixture: C4ProcessFixture) async throws -> C4ProcessHistory {
        let result = try await C4ProcessChild.run(fixture.request(.history), in: fixture)
        guard result.status == C4ProcessChild.replied, let value = result.reply?.history else { throw C4ProcessSetup.fixture }
        return value
    }

    @Test(arguments: [C4ProcessStage.waiting, .receiving, .publishing])
    func actualKilledProducerColdAuthorizationCompletesFromZeroWithoutChangingOldFacts(stage: C4ProcessStage) async throws {
        await C4ColdProcessDriver.performIfRequested()
        let fixture = try C4ProcessFixture()
        let witness = try await C4ProcessChild.produceAndKill(fixture, at: stage)
        let before = try await history(fixture), files = try fixture.audio(), traffic = try fixture.traffic()
        let old = try #require(before.items[1].attempts.last)
        let result = try await C4ColdProcessDriver.run(request(fixture, previous: old.id), fixture: fixture)
        #expect(Set([getpid(), witness.processID, result.pid]).count == 3)
        #expect(result.issue == nil && result.saved && result.registered)
        #expect(result.initialBytes == [0] && result.sourceBegins == 1)
        let after = try #require(result.history)
        #expect(after.items.map(\.id) == before.items.map(\.id))
        #expect(after.items[0] == before.items[0]) // prior completed copy/history stays intact
        #expect(after.items[2] == before.items[2]) // approved but unstarted item stays untouched
        let target = after.items[1]
        #expect(target.attempts.count == 2 && target.attempts.map(\.ordinal) == [1, 2])
        #expect(target.attempts[0] == old)
        #expect(target.attempts[1].id != old.id)
        #expect(target.attempts[1].checkpoints.prefix(2).map(\.sequence) == [1, 2])
        #expect(target.attempts[1].checkpoints.prefix(2).map(\.effectiveBytes) == [0, 0])
        #expect(target.attempts[1].historicalMode == "manualRetry")
        #expect(target.attempts[1].reopenState == "registered" && target.currentAttemptID == target.attempts[1].id)
        let currentFiles = try fixture.audio()
        for (name, value) in files { #expect(currentFiles[name] == value) }
        let expected = try c4ProcessPayload(1)
        let savedPath = try #require(target.attempts[1].factCopyPath)
        #expect(currentFiles[savedPath]?.bytes == expected)
        #expect(!files.keys.contains(savedPath)) // no reuse/mixing of an old part path
        #expect(try fixture.traffic() == traffic + ["cold-verify " + c4ProcessNames[1], "cold-begin " + c4ProcessNames[1]])
        #expect(try await history(fixture) == after) // another new public reader process
    }

    @Test(arguments: [C4ProcessStage.commitUnknown, .commitReturnLost, .registered])
    func publishedUnknownAndRegisteredFactsRefuseDefaultRetryWithoutSource(stage: C4ProcessStage) async throws {
        await C4ColdProcessDriver.performIfRequested()
        let fixture = try C4ProcessFixture()
        _ = try await C4ProcessChild.produceAndKill(fixture, at: stage)
        let before = try await history(fixture), files = try c4Files(fixture.root), traffic = try fixture.traffic()
        let old = try #require(before.items[1].attempts.last)
        let result = try await C4ColdProcessDriver.run(request(fixture, previous: old.id), fixture: fixture)
        #expect(result.issue == .operationConflict)
        #expect(!result.saved && result.sourceBegins == 0 && result.initialBytes.isEmpty)
        #expect(result.history == before)
        #expect(try c4Files(fixture.root) == files)
        #expect(try fixture.traffic() == traffic)
    }

    @Test func killedPublisherPartAllowsColdRetryThroughThePersistentInventory() async throws {
        await C4ColdProcessDriver.performIfRequested()
        let fixture = try C4ProcessFixture()
        _ = try await C4ProcessChild.produceAndKill(fixture, at: .publishing)
        let before = try await history(fixture), files = try fixture.audio()
        let old = try #require(before.items[1].attempts.last)
        let result = try await C4ColdProcessDriver.run(request(fixture, previous: old.id, action: .persistentRetry), fixture: fixture)
        #expect(result.issue == nil && result.saved && result.registered)
        #expect(result.initialBytes == [0] && result.sourceBegins == 1)
        let after = try #require(result.history)
        #expect(after.items[0] == before.items[0] && after.items[2] == before.items[2])
        #expect(after.items[1].attempts.first == old)
        #expect(after.items[1].attempts.map(\.ordinal) == [1, 2])
        let currentFiles = try fixture.audio()
        for (name, value) in files { #expect(currentFiles[name] == value) }
    }

    @Test(arguments: [C4ProcessStage.receiving, .publishing])
    func startupReconciliationStillAllowsAnExplicitColdRetryFromZero(stage: C4ProcessStage) async throws {
        await C4ColdProcessDriver.performIfRequested()
        let fixture = try C4ProcessFixture()
        _ = try await C4ProcessChild.produceAndKill(fixture, at: stage)
        let before = try await history(fixture), files = try fixture.audio(), traffic = try fixture.traffic()
        let old = try #require(before.items[1].attempts.last)
        let result = try await C4ColdProcessDriver.run(request(fixture, previous: old.id, action: .reconciledRetry), fixture: fixture)
        #expect(result.issue == nil && result.saved && result.registered)
        #expect(result.initialBytes == [0] && result.sourceBegins == 1)
        let after = try #require(result.history), target = after.items[1]
        #expect(after.items[0] == before.items[0] && after.items[2] == before.items[2])
        #expect(target.attempts.map(\.ordinal) == [1, 2])
        #expect(target.attempts.first?.id == old.id && target.attempts.first?.checkpoints == old.checkpoints)
        #expect(target.attempts.first?.factState == "pendingReview") // reconciliation really ran first
        let currentFiles = try fixture.audio()
        for (name, value) in files { #expect(currentFiles[name] == value) }
        if result.sourceBegins == 1 {
            #expect(try fixture.traffic() == traffic + ["cold-verify " + c4ProcessNames[1], "cold-begin " + c4ProcessNames[1]])
        }
    }

    @Test func noNewAuthorizationReopensOnlyHistoryWithZeroRequests() async throws {
        await C4ColdProcessDriver.performIfRequested()
        let fixture = try C4ProcessFixture()
        _ = try await C4ProcessChild.produceAndKill(fixture, at: .receiving)
        let before = try await history(fixture), files = try c4Files(fixture.root), traffic = try fixture.traffic()
        let id = try #require(before.items[1].currentAttemptID)
        let result = try await C4ColdProcessDriver.run(request(fixture, previous: id, action: .noGrant), fixture: fixture)
        #expect(result.issue == nil && !result.saved && result.sourceBegins == 0)
        #expect(result.history == before)
        #expect(try c4Files(fixture.root) == files)
        #expect(try fixture.traffic() == traffic)
    }

    @Test func freshLiveVerificationRefusalDoesNotSendDownloadOrRemoveTheOldPart() async throws {
        await C4ColdProcessDriver.performIfRequested()
        let fixture = try C4ProcessFixture()
        _ = try await C4ProcessChild.produceAndKill(fixture, at: .publishing)
        let before = try await history(fixture), files = try fixture.audio(), traffic = try fixture.traffic()
        let id = try #require(before.items[1].currentAttemptID)
        let result = try await C4ColdProcessDriver.run(request(fixture, previous: id, action: .failedLiveVerification), fixture: fixture)
        #expect(!result.saved && result.sourceBegins == 0 && result.initialBytes.isEmpty)
        let currentFiles = try fixture.audio()
        for (name, value) in files { #expect(currentFiles[name] == value) }
        #expect(try fixture.traffic() == traffic)
        let after = try #require(result.history)
        #expect(after.items[1].attempts.count == 2)
        #expect(after.items[1].attempts[1].checkpoints.allSatisfy { $0.effectiveBytes == 0 })
        #expect(after.items[0] == before.items[0] && after.items[2] == before.items[2])
    }
}
#endif
