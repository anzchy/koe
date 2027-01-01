#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeStore

@Suite(.serialized, .storeExecutor) struct C4ColdRetryAuthorizationTests {
    @Test func actualExclusiveWriterRefusesANewProcessWhilePublishingAcknowledgementIsHeld() async throws {
        let held = try await C4ColdHeldFixture.make()
        #expect(await held.sourceCounts() == [1, 0])
        let before = try held.fixture.traffic()
        let result = try await C4ProcessChild.run(held.fixture.request(.history), in: held.fixture)
        #expect(result.status == C4ProcessChild.refused)
        #expect(result.reply?.issue == .writerBusy)
        #expect(try held.fixture.traffic() == before)
        await held.finish()
        let reopened = try await C4ProcessChild.run(held.fixture.request(.history), in: held.fixture)
        #expect(reopened.status == C4ProcessChild.replied)
        #expect(reopened.reply?.issue == nil && reopened.reply?.history != nil)
    }

    @Test func exclusiveDatabaseReopenAndUnretiredRuntimeAreDifferentFacts() async throws {
        let held = try await C4ColdHeldFixture.make()
        #expect(await held.sourceCounts() == [1, 0])
        await held.library.close()
        // Reopen is a DB fact, not a runtime-quiescence permit. Existing close
        // semantics may allow it; a future canonical activity pin may keep it
        // busy. Neither result is treated as authorization to send anything.
        let result = try await C4ProcessChild.run(held.fixture.request(.history), in: held.fixture)
        if result.status == C4ProcessChild.replied {
            #expect(result.reply?.issue == nil && result.reply?.history != nil)
            print("C4_COLD_OBSERVATION database-open=acquired runtime=publishing-held")
        } else {
            #expect(result.status == C4ProcessChild.refused && result.reply?.issue == .writerBusy)
            print("C4_COLD_OBSERVATION database-open=busy runtime=publishing-held")
        }
        #expect(await held.sourceCounts() == [1, 0])
        await held.finish()
        let afterRetirement = try await C4ProcessChild.run(held.fixture.request(.history), in: held.fixture)
        #expect(afterRetirement.status == C4ProcessChild.replied)
        #expect(afterRetirement.reply?.issue == nil && afterRetirement.reply?.history != nil)
    }
}
#endif
