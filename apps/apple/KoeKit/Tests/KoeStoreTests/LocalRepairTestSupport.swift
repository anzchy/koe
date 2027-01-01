#if os(macOS)
import Foundation
import Darwin
import Testing
import GRDB
import KoeDownload
@testable import KoeStore

// Independent observations: names, inodes and rows are counted here directly and
// never derived from a LocalRepair report.
struct RepairFiles: Equatable, CustomStringConvertible {
    let partials: Int
    let formals: Int
    let inodes: Int
    var description: String { "partials=\(partials) formals=\(formals) inodes=\(inodes)" }
}
struct RepairSetupFailure: Error {}
func repairFiles(_ audio: URL) throws -> RepairFiles {
    let names = try FileManager.default.contentsOfDirectory(atPath: audio.path)
    var nodes = Set<UInt64>()
    for name in names {
        var value = stat(); guard lstat(audio.appendingPathComponent(name).path, &value) == 0 else { throw RepairSetupFailure() }
        nodes.insert(UInt64(value.st_ino))
    }
    return .init(partials: names.filter { $0.hasPrefix(".partial-") }.count, formals: names.filter { $0.hasSuffix(".ogg") }.count, inodes: nodes.count)
}
// [logical recordings, local copies, registration operations]
func repairRows(_ library: KoeLibrary) async throws -> [Int] {
    try await library.withValidatedDatabase { db in try db.validatedRead { connection in
        try ["logical_recordings", "local_copies", "registration_operations"].map { try Int.fetchOne(connection, sql: "SELECT count(*) FROM \($0)") ?? -1 }
    } }
}
func repairMode(_ url: URL, _ mode: mode_t) { #expect(chmod(url.path, mode) == 0) }
func repairExists(_ url: URL) -> Bool { var value = stat(); return lstat(url.path, &value) == 0 }

struct RepairRun: Sendable {
    let report: DownloadReport
    let material: DownloadPreparedPublication?
    let operation: OperationID?
}
private final class RepairMaterial: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DownloadPreparedPublication?
    func set(_ next: DownloadPreparedPublication?) { lock.lock(); if let next { value = next }; lock.unlock() }
    func get() -> DownloadPreparedPublication? { lock.lock(); defer { lock.unlock() }; return value }
}
// One real managed download through the actual Queue, FileStore and Store.
func repairDownload(_ fixture: PR46Fixture, _ index: Int = 0, observer: ManagedPublicationObserver? = nil,
                    fault: DownloadDiskFault = .none) async throws -> RepairRun {
    let material = RepairMaterial()
    let probe = DownloadPublicationProbe(synchronous: { phase, context in if phase == .prepared { material.set(context.prepared) } })
    let queue = DownloadQueue(source: fixture.source(), directory: try DownloadDirectory(root: fixture.audio, fault: fault),
                              publicationProbe: probe, managedPolicy: fixture.policy(observer: observer))
    do {
        let id = try await queue.enqueue(fixture.request(index)), events = await queue.events(for: id)
        try await queue.start(); let report = try await pr46Report(events)
        await queue.shutdown()
        return .init(report: report, material: material.get(), operation: report.registration.map { OperationID($0.operationID) })
    } catch { await queue.shutdown(); throw error }
}
// Real residue: registration really committed, then the real directory refused
// the redundant-name removal because its permission was withdrawn.
func repairResidue(_ fixture: PR46Fixture, _ index: Int = 0) async throws -> (operation: OperationID, part: URL, formal: URL) {
    let audio = fixture.audio
    let run = try await repairDownload(fixture, index, observer: { phase, _ in if phase == .beforeTemporaryUnlink { repairMode(audio, 0o500) } })
    repairMode(audio, 0o700)
    guard case .saved(let copy) = run.report.download, let operation = run.operation, let material = run.material,
          run.report.registration?.state == .registered, run.report.registration?.requiresReview == true,
          repairExists(material.partialLocation), repairExists(copy.location) else { throw RepairSetupFailure() }
    return (operation, material.partialLocation, copy.location)
}
func repairSetTitle(_ library: KoeLibrary, _ recording: RecordingID, _ title: String) async throws {
    let key = recording.rawValue.uuidString.lowercased()
    try await library.withValidatedDatabase { db in try db.validatedWrite {
        try $0.execute(sql: "UPDATE logical_recordings SET title=? WHERE recording_id=?", arguments: [title, key])
    } }
}
#endif
