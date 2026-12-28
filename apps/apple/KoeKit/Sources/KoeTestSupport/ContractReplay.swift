import Foundation
import KoeProtocol
import KoeTransport

public enum ReplayExecutionFailure: String, Equatable, Sendable {
    case transportFailure, unexpectedFailure
}

public struct ListReplayResult: Equatable, Sendable {
    public let id: String
    public let expectedAcceptance: Bool
    public let observedAcceptance: Bool
    public let entryCount: Int?
    public let failure: ProtocolFailure?
    public let executionFailure: ReplayExecutionFailure?
    // An infrastructure failure is never evidence that a negative vector was rejected.
    public var passed: Bool { executionFailure == nil && expectedAcceptance == observedAcceptance }

    public var cliLine: String {
        let expected = expectedAcceptance ? "accept" : "reject"
        let observed = observedAcceptance ? "accept" : "reject"
        let reason = executionFailure?.rawValue ?? failure.map { String(describing: $0) } ?? "unclassified"
        let detail = entryCount.map { "entries=\($0)" } ?? "reason=\(reason)"
        return "\(passed ? "PASS" : "FAIL") \(id) expected=\(expected) observed=\(observed) \(detail)"
    }
}

public enum ContractReplay {
    public static func run(
        _ contract: ReceiveContract,
        makeTransport: @Sendable ([Data]) throws -> any ByteTransport = { TransportStub(notifications: $0) }
    ) async -> [ListReplayResult] {
        var results: [ListReplayResult] = []
        for vector in contract.lists {
            do {
                let wire = try makeTransport(vector.notifications.map(SyntheticHex.decode))
                let entries = try await OfflineListQuery.read(channel: SafeCommandChannel(transport: wire),
                                                              independentCount: vector.count)
                results.append(ListReplayResult(id: vector.id, expectedAcceptance: vector.accept,
                                                observedAcceptance: true, entryCount: entries.count,
                                                failure: nil, executionFailure: nil))
            } catch let failure as ProtocolFailure {
                results.append(ListReplayResult(id: vector.id, expectedAcceptance: vector.accept,
                                                observedAcceptance: false, entryCount: nil,
                                                failure: failure, executionFailure: nil))
            } catch {
                // Do not expose underlying errors or reinterpret failed execution as
                // protocol validation. This also covers an unconfirmed/unknown send.
                results.append(ListReplayResult(id: vector.id, expectedAcceptance: vector.accept,
                                                observedAcceptance: false, entryCount: nil, failure: nil,
                                                executionFailure: error is TransportFailure ? .transportFailure : .unexpectedFailure))
            }
        }
        return results
    }
}
