import Foundation
import KoeProtocol
import KoeSession

public enum CardDownloadFailure: Error, Equatable, Sendable {
    case authorizationRequired, incompleteList, invalidTarget, outputNotConfirmed, revoked, busy, staleAttempt, identityChanged, notSupported
}
// Metadata exactly as the strict list decoder reads it from the card.
struct CardRecordingKey: Hashable, Sendable {
    let name: String
    let time: String
    let size: UInt64
    init(_ entry: RecordingEntry) throws {
        let wire = try Frame(command: 0x43, body: Data("1,\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);".utf8)).encoded()
        guard let row = try ListResponse.decode(notifications: [wire], independentCount: 1).first else { throw CardDownloadFailure.invalidTarget }
        name = row.originalName; time = row.recordedTime; size = row.byteCount
    }
}
/// The user's confirmed choice from one complete list. It names every recording
/// that may be requested; nothing else can be downloaded with it.
public struct CardDownloadAuthorization: Sendable {
    public let id = UUID()
    public let snapshot: ListSnapshot
    public let targets: [RecordingEntry]
    public let outputDirectory: URL
    public init(snapshot: ListSnapshot, targets: [RecordingEntry], outputDirectory: URL,
                confirmedTargets: Bool, confirmedOutput: Bool) throws {
        guard confirmedTargets else { throw CardDownloadFailure.authorizationRequired }
        guard confirmedOutput, outputDirectory.isFileURL, !outputDirectory.path.isEmpty else { throw CardDownloadFailure.outputNotConfirmed }
        guard snapshot.completeness == .complete, let count = snapshot.independentCount,
              (1...ReceiveLimits.maximumListCount).contains(count), count == snapshot.entries.count,
              snapshot.coveredRanges.count <= count,
              snapshot.coveredRanges.allSatisfy({ $0.lowerBound >= 1 && $0.upperBound <= count && $0.count <= 5 }),
              Set(snapshot.coveredRanges.flatMap(Array.init)) == Set(1...count),
              case .verifiedSerial(let serial) = snapshot.session.identity, !serial.isEmpty,
              snapshot.session.firmware.advertisementVersion == "0.2.5", snapshot.session.firmware.deviceInformationVersion == "0.2.5" else { throw CardDownloadFailure.incompleteList }
        let all = try snapshot.entries.map(CardRecordingKey.init)
        let selected = try targets.map(CardRecordingKey.init)
        guard !selected.isEmpty, Set(all.map(\.name)).count == all.count, Set(selected).count == selected.count,
              selected.allSatisfy({ all.contains($0) }) else { throw CardDownloadFailure.invalidTarget }
        self.snapshot = snapshot; self.targets = targets; self.outputDirectory = outputDirectory.standardizedFileURL
    }
    func allows(_ request: DownloadRequest) -> Bool {
        guard request.session.identity == snapshot.session.identity, request.session.firmware == snapshot.session.firmware, let key = try? CardRecordingKey(request.entry) else { return false }
        return targets.contains { (try? CardRecordingKey($0)) == key }
    }
}
