import Foundation
import KoeProtocol
import KoeTransport

public struct ListReplayResult: Equatable, Sendable {
    public let id: String
    public let expectedAcceptance: Bool
    public let observedAcceptance: Bool
    public let entryCount: Int?
    public let failure: ProtocolFailure?
    public var passed: Bool { expectedAcceptance == observedAcceptance }
}

public enum ContractReplay {
    public static func run(_ contract: ReceiveContract) async -> [ListReplayResult] {
        var results: [ListReplayResult] = []
        for vector in contract.lists {
            do {
                let wire = TransportStub(notifications: try vector.notifications.map(SyntheticHex.decode))
                let entries = try await OfflineListQuery.read(channel: SafeCommandChannel(transport: wire),
                                                              independentCount: vector.count)
                results.append(ListReplayResult(id: vector.id, expectedAcceptance: vector.accept,
                                                observedAcceptance: true, entryCount: entries.count, failure: nil))
            } catch {
                results.append(ListReplayResult(id: vector.id, expectedAcceptance: vector.accept,
                                                observedAcceptance: false, entryCount: nil,
                                                failure: error as? ProtocolFailure ?? .invalidList))
            }
        }
        return results
    }
}
