#if os(macOS)
import Foundation
import Dispatch
import Darwin
import GRDB
import KoeDownload
@testable import KoeStore

// Setup problems are never evidence: a missing helper, a missing route, a deadline
// or a child that died in any other way all throw.
enum C6CleanupSetup: Error { case helperNotBuilt, notRouted, deadline, tooMuchOutput, notKilledByUs, fixture }

private final class C6CleanupOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func append(_ data: Data) { lock.lock(); if bytes.count <= 4_096 { bytes.append(data) }; lock.unlock() }
    func value() -> Data { lock.lock(); defer { lock.unlock() }; return bytes }
}
struct C6CleanupChildEnd: Sendable { let held: Bool, code: Int32, output: String }

// One synthetic library with one real leftover, owned by this test alone.
final class C6CleanupScene {
    static let title = "synthetic-kept-title"
    let fixture: PR46Fixture, operation: OperationID, part: URL, formal: URL
    private init(_ fixture: PR46Fixture, _ residue: (operation: OperationID, part: URL, formal: URL)) {
        self.fixture = fixture; operation = residue.operation; part = residue.part; formal = residue.formal
    }
    deinit { try? FileManager.default.removeItem(at: fixture.parent) }

    // reuse: a repeated part beside the kept original. Otherwise the part is still
    // the second name of the published file. Registration is committed in both.
    static func make(reuse: Bool) async throws -> C6CleanupScene {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-c6-cleanup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try Data("koe-c6-cleanup-v1\n".utf8).write(to: parent.appendingPathComponent(".koe-c6-cleanup-v1"), options: .withoutOverwriting)
            let fixture = try await PR46Fixture.make(parent: parent)
            if reuse { _ = try await repairDownload(fixture) }
            let residue = try await repairResidue(fixture)
            try await fixture.library.withValidatedDatabase { db in try db.validatedWrite {
                try $0.execute(sql: "UPDATE logical_recordings SET title=?", arguments: [title])
            } }
            await fixture.library.close() // the child needs the writer lock
            return C6CleanupScene(fixture, residue)
        } catch { try? FileManager.default.removeItem(at: parent); throw error }
    }
    func reopen() async throws -> KoeLibrary { try await KoeLibrary.open(.openExisting(fixture.reference)) }

    func child(_ boundary: String) async throws -> C6CleanupChildEnd {
        let arguments = [fixture.parent.path, fixture.reference.libraryID.rawValue.uuidString, operation.rawValue.uuidString, boundary]
        defer { withExtendedLifetime(self) {} } // the directory outlives the child
        return try await StoreTestBlocking.run { try Self.child(arguments, boundary: boundary) }
    }
    // Synchronous ONLY on StoreTestBlocking. Kills only the process it started,
    // and only after the exact ready line.
    private static func child(_ arguments: [String], boundary: String) throws -> C6CleanupChildEnd {
        var package = URL(fileURLWithPath: #filePath); for _ in 0..<3 { package.deleteLastPathComponent() }
        let process = Process(), input = Pipe(), output = Pipe(), captured = C6CleanupOutput()
        let activity = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0), drained = DispatchSemaphore(value: 0)
        process.executableURL = package.appendingPathComponent(".build/debug/RetentionProcessHarness")
        guard FileManager.default.isExecutableFile(atPath: process.executableURL!.path) else { throw C6CleanupSetup.helperNotBuilt }
        process.arguments = ["--c6-cleanup-child-v1"] + arguments
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil; drained.signal() } else { captured.append(bytes) }
            activity.signal()
        }
        process.terminationHandler = { _ in ended.signal(); activity.signal() }
        try process.run(); try output.fileHandleForWriting.close()
        let ready = Data("C6_CLEANUP_READY \(boundary)\n".utf8), deadline = DispatchTime.now() + 10
        var late = false
        while process.isRunning, !late, captured.value().count < ready.count { late = activity.wait(timeout: deadline) != .success }
        let held = process.isRunning && captured.value() == ready
        // Anything else that still runs after the deadline is stopped too, but never counted.
        if !held, !late { late = ended.wait(timeout: deadline) != .success; if !late { ended.signal() } }
        if held || late { kill(process.processIdentifier, SIGKILL) }
        guard ended.wait(timeout: .now() + 5) == .success, drained.wait(timeout: .now() + 5) == .success else { throw C6CleanupSetup.deadline }
        try? input.fileHandleForWriting.close()
        let bytes = captured.value()
        if late { throw C6CleanupSetup.deadline }
        if bytes.count > 4_096 { throw C6CleanupSetup.tooMuchOutput }
        if held {
            guard process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL, bytes == ready else { throw C6CleanupSetup.notKilledByUs }
        } else {
            guard process.terminationReason == .exit else { throw C6CleanupSetup.notKilledByUs }
            if process.terminationStatus == 64 { throw C6CleanupSetup.notRouted }
        }
        return .init(held: held, code: process.terminationStatus, output: String(decoding: bytes, as: UTF8.self))
    }
}
func c6CleanupInode(_ url: URL) throws -> UInt64 {
    var value = stat(); guard lstat(url.path, &value) == 0 else { throw C6CleanupSetup.fixture }; return UInt64(value.st_ino)
}
func c6CleanupTitles(_ library: KoeLibrary) async throws -> [String] {
    try await library.withValidatedDatabase { db in try db.validatedRead { try String.fetchAll($0, sql: "SELECT title FROM logical_recordings") } }
}
#endif
