#if os(macOS)
import Foundation
import Dispatch
import Darwin
import CryptoKit
import KoeDownload
import KoeStore

extension PR46Fixture { var rootForC4: URL { reference.location } }

func c4Start(_ store: TaskJournalStore, _ batch: BatchID, _ seed: TaskJournalItemSeed) async throws -> TaskJournalAttemptBinding {
    try await store.startAttempt(in: batch, item: seed, attemptID: AttemptID(), runtimeItemID: UUID(),
                                 processEpoch: UUID(), mode: .ordinary, replacing: nil)
}
func c4Checkpoint(_ binding: TaskJournalAttemptBinding, _ sequence: UInt64, _ phase: DownloadLifecyclePhase,
                  _ bytes: UInt64, runtimeItem: UUID? = nil, attempt: UUID? = nil, epoch: UUID? = nil,
                  target: UInt64? = nil, operation: UUID? = nil,
                  registration: ManagedRegistrationAcknowledgement? = nil, issue: DownloadIssue? = nil) throws -> DownloadLifecycleCheckpoint {
    try .init(itemID: runtimeItem ?? binding.runtimeItemID, attemptID: attempt ?? binding.attemptID.rawValue,
              processEpoch: epoch ?? binding.processEpoch, sequence: sequence, phase: phase,
              effectiveBytes: bytes, targetBytes: target ?? binding.targetBytes,
              operationID: operation, registration: registration, issue: issue)
}
func c4HistoryIntent(_ f: PR46Fixture, _ batch: BatchID, _ seed: TaskJournalItemSeed,
                     _ binding: TaskJournalAttemptBinding) -> DownloadRegistrationIntent {
    .init(libraryID: f.reference.libraryID, operationID: OperationID(), attemptID: binding.attemptID,
          batchID: batch, itemID: ItemID(binding.runtimeItemID), recordingID: RecordingID(),
          source: .init(id: SourceID(), verifiedSerial: seed.source.verifiedSerial, originalName: seed.source.originalName,
                        recordedTime: seed.source.recordedTime, byteCount: seed.source.byteCount),
          selection: .init(sessionGeneration: f.choices[0].session.generation, selectionID: UUID(),
                           independentCount: 2, observedCount: 2, matchingTargets: 1), mode: .ordinary)
}
func c4PublishForHistory(_ f: PR46Fixture, _ batch: BatchID, _ seed: TaskJournalItemSeed,
                         _ binding: TaskJournalAttemptBinding) async throws -> DownloadPublicationReceipt {
    let intent = c4HistoryIntent(f, batch, seed, binding)
    let handoff = DownloadRegistrationHandoff(library: f.library)
    try await handoff.persistIntent(intent)
    let part = try ManagedRelativePath("audio/.partial-c4-" + UUID().uuidString.lowercased())
    let location = f.reference.location.appendingPathComponent(part.value)
    try f.bytes.write(to: location, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: location); try file.synchronize(); try file.close()
    var object = stat()
    guard lstat(location.path, &object) == 0 else { throw StoreIssue.storageUnavailable }
    let copyID = CopyID()
    let copy = LibraryCopy(id: copyID,
        relativePath: try ManagedRelativePath("audio/" + copyID.rawValue.uuidString.lowercased() + ".ogg"),
        byteCount: UInt64(f.bytes.count), sha256: SHA256.hash(data: f.bytes).map { String(format: "%02x", $0) }.joined(), evidence: .p1StrictOgg)
    let receipt = DownloadPublicationReceipt(intent: intent, part: part, proposedCopy: copy,
        partObject: .init(device: UInt64(truncatingIfNeeded: object.st_dev), inode: UInt64(object.st_ino)), disposition: .publishNew)
    try await handoff.persistValidatedReceipt(receipt)
    try FileManager.default.linkItem(at: location, to: f.reference.location.appendingPathComponent(copy.relativePath.value))
    return receipt
}

// Independent REAL child reads the persisted SQL rows after library close. It
// does not replace the later required public-history reader in another process.
func c4ReadInSQLiteProcess(_ root: ManagedLibraryRoot, _ query: String) throws -> [String] {
    let process = Process(), output = Pipe(), errors = Pipe(), done = DispatchSemaphore(value: 0)
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = ["-readonly", "-batch", "-noheader", LibraryLayout(root: root).databaseLocation.path, query]
    process.standardOutput = output; process.standardError = errors
    process.terminationHandler = { _ in done.signal() }
    try process.run()
    try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
    guard done.wait(timeout: .now() + 8) == .success else {
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        throw PR46SetupFailure.deadline
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    _ = errors.fileHandleForReading.readDataToEndOfFile()
    guard process.terminationStatus == 0, data.count < 4096 else { throw PR46SetupFailure.incompleteControl }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}
#endif
