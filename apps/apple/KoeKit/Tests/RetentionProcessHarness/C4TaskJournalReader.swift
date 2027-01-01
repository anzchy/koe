#if os(macOS)
import Foundation
import Darwin
import KoeStore

private struct C4ReaderRequest: Decodable {
    let schema: UInt8
    let action: String
    let root: ManagedLibraryRoot
    let batchID: BatchID
}
private struct C4ReaderCheckpoint: Encodable {
    let sequence: UInt64
    let phase: String
    let effectiveBytes: UInt64
    let targetBytes: UInt64
}
private struct C4ReaderAttempt: Encodable {
    let id: AttemptID
    let ordinal: UInt64
    let processEpoch: UUID
    let historicalMode: String
    let operationID: OperationID?
    let recordingID: RecordingID?
    let reopenState: String
    let checkpoints: [C4ReaderCheckpoint]
}
private struct C4ReaderItem: Encodable {
    let id: ItemID
    let position: UInt64
    let currentAttemptID: AttemptID?
    let attempts: [C4ReaderAttempt]
}
private struct C4ReaderReply: Encodable {
    let schema: UInt8 = 1
    let batchID: BatchID
    let present: Bool
    let items: [C4ReaderItem]
}
private enum C4ReaderFailure: Error { case invalidFixture }

/// Independently compilable reader for the EXISTING helper. Root's unique main
/// owner connects run(CommandLine.arguments) after this file really compiles.
/// A non-C4 flag returns nil without inspecting paths or changing C5 behavior.
enum C4TaskJournalReader {
    static func run(_ arguments: [String]) async -> Int32? {
        guard arguments.count > 1, arguments[1] == "--c4-task-journal-test-v1" else { return nil }
        var library: KoeLibrary?
        do {
            guard arguments.count == 5 else { throw C4ReaderFailure.invalidFixture }
            let supplied = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL
            let sandbox = supplied.resolvingSymlinksInPath()
            let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
            guard supplied == sandbox, sandbox.deletingLastPathComponent() == temporary,
                  sandbox.lastPathComponent.hasPrefix("koe-c4-history-") else { throw C4ReaderFailure.invalidFixture }
            let directory = open(sandbox.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw C4ReaderFailure.invalidFixture }
            defer { _ = Darwin.close(directory) }
            let marker = try readFile(".koe-c4-history-fixture-v1", in: directory, limit: 128)
            guard marker == Data("c4-isolated-history-fixture-v1".utf8) else { throw C4ReaderFailure.invalidFixture }
            let input = URL(fileURLWithPath: arguments[3]).standardizedFileURL
            let output = URL(fileURLWithPath: arguments[4]).standardizedFileURL
            guard input.deletingLastPathComponent() == sandbox, output.deletingLastPathComponent() == sandbox,
                  input != output, ![".", "..", ".koe-c4-history-fixture-v1"].contains(output.lastPathComponent) else { throw C4ReaderFailure.invalidFixture }
            let request = try JSONDecoder().decode(C4ReaderRequest.self, from: readFile(input.lastPathComponent, in: directory, limit: 65_536))
            guard request.schema == 1, request.action == "history",
                  request.root.location.standardizedFileURL.appendingPathComponent("", isDirectory: true)
                    == sandbox.appendingPathComponent("library", isDirectory: true) else { throw C4ReaderFailure.invalidFixture }
            let opened = try await KoeLibrary.open(.openExisting(request.root))
            library = opened
            let history = try await TaskJournalStore(library: opened).history(for: request.batchID)
            await opened.close(); library = nil
            let items = history?.items.map { item in
                C4ReaderItem(id: item.id, position: item.position, currentAttemptID: item.currentAttemptID,
                    attempts: item.attempts.map { attempt in
                        C4ReaderAttempt(id: attempt.id, ordinal: attempt.ordinal, processEpoch: attempt.processEpoch,
                            historicalMode: attempt.historicalMode.rawValue, operationID: attempt.operationID,
                            recordingID: attempt.recordingID, reopenState: attempt.reopenState.rawValue,
                            checkpoints: attempt.checkpoints.map { .init(sequence: $0.sequence, phase: $0.phase.rawValue,
                                effectiveBytes: $0.effectiveBytes, targetBytes: $0.targetBytes) })
                    })
            } ?? []
            let encoded = try JSONEncoder().encode(C4ReaderReply(batchID: request.batchID, present: history != nil, items: items))
            guard encoded.count <= 1_048_576 else { throw C4ReaderFailure.invalidFixture }
            // Descriptor-relative exclusive output: no old response/sentinel or
            // link is overwritten, and no raw snapshot is printed publicly.
            let fd = openat(directory, output.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw C4ReaderFailure.invalidFixture }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else { throw C4ReaderFailure.invalidFixture }
            try file.write(contentsOf: encoded); try file.synchronize()
            return 0
        } catch {
            await library?.close()
            if let data = try? JSONEncoder().encode(StoreDiagnostic(phase: .query, issue: error as? StoreIssue ?? .invalidRequest)) {
                FileHandle.standardError.write(data)
            }
            return 64
        }
    }

    private static func readFile(_ name: String, in directory: Int32, limit: Int) throws -> Data {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { throw C4ReaderFailure.invalidFixture }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw C4ReaderFailure.invalidFixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              metadata.st_size > 0, metadata.st_size <= Int64(limit) else { throw C4ReaderFailure.invalidFixture }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, data.count == Int(metadata.st_size) else { throw C4ReaderFailure.invalidFixture }
        return data
    }
}
#endif
