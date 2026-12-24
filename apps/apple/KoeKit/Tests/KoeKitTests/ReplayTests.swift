import Foundation
import Testing
import KoeProtocol
import KoeTransport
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

    @Test func transportErrorsNeverPassExpectedRejections() async throws {
        let contract = try ReceiveContract.load(from: repositoryContractURL())
        let results = await ContractReplay.run(contract, makeTransport: { _ in ReadFailureWire() })
        #expect(results.count == 9)
        #expect(results.allSatisfy { !$0.passed })
        #expect(results.allSatisfy { $0.failure == nil })
        #expect(results.allSatisfy { $0.executionFailure == .transportFailure })
        let rejected = try #require(results.first { $0.id == "timeout" })
        #expect(rejected.cliLine == "FAIL timeout expected=reject observed=reject reason=transportFailure")
    }

    @Test func unexpectedErrorsNeverPassExpectedRejections() async throws {
        let contract = try ReceiveContract.load(from: repositoryContractURL())
        let results = await ContractReplay.run(contract, makeTransport: { _ in throw SyntheticReplayError() })
        #expect(results.count == 9)
        #expect(results.allSatisfy { !$0.passed })
        #expect(results.allSatisfy { $0.failure == nil })
        #expect(results.allSatisfy { $0.executionFailure == .unexpectedFailure })
        let rejected = try #require(results.first { $0.id == "timeout" })
        #expect(rejected.cliLine == "FAIL timeout expected=reject observed=reject reason=unexpectedFailure")
    }

    @Test(arguments: [SendOutcome.notSent, .unknown])
    func unconfirmedSendIsExecutionFailure(outcome: SendOutcome) async throws {
        let contract = try ReceiveContract.load(from: repositoryContractURL())
        let results = await ContractReplay.run(contract, makeTransport: { notifications in
            TransportStub(outcome: outcome, notifications: notifications)
        })
        #expect(results.allSatisfy { !$0.passed && $0.executionFailure == .transportFailure && $0.failure == nil })
    }
}

private struct SyntheticReplayError: Error {}
private struct ReadFailureWire: ByteTransport {
    func write(_ bytes: Data) async throws -> SendOutcome { .sent }
    func readWindow() async throws -> [Data] { throw TransportFailure.unconfirmedSend }
}
