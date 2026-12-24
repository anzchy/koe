import Foundation
import Testing
import KoeProtocol
import KoeTestSupport

@Suite struct ReplayTests {
    @Test func cliReplayUsesEveryVectorAndReportsTimeoutAsRejection() async throws {
        let contract = try ReceiveContract.load(from: repositoryContractURL())
        let result = await ContractReplay.run(contract)
        #expect(result.map(\.id) == contract.lists.map(\.id))
        #expect(result.count == 9)
        #expect(result.allSatisfy { $0.passed })
        #expect(result.filter(\.observedAcceptance).count == 3)
        let timeout = try #require(result.first { $0.id == "timeout" })
        #expect(timeout.failure == .timeout)
        #expect(timeout.entryCount == nil)
        #expect(!timeout.observedAcceptance)
    }
}
