#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Synchronization

// Parent test supervision only. No Process/Pipe crosses an await. Callers keep
// fixture owners alive until this returns; assertions belong to the test task.
enum StoreParentIssue: Error, Sendable {
    case unsafeFixture, readyMissing, outputLimit
    case deadline(ready: Bool, status: Int32, reason: StoreParentReason)
}
enum StoreParentReason: Equatable, Sendable { case exit, uncaughtSignal }
struct StoreParentObservation: Sendable {
    let status: Int32
    let reason: StoreParentReason
    let stdout: Data
    let stderr: Data
    let pid: Int32
    let workerWasMainThread: Bool
}
struct StoreParentLaunch: Sendable {
    let executable: URL
    let arguments: [String]
    let sandbox: URL
    let seconds: Int
    var environment: [String: String]? = nil
    var holdInput = false
    var killAtReady: Data? = nil
    // Mechanism control uses the existing real CLI hold protocol only. This
    // synchronized stdin channel exports neither Process nor raw descriptors.
    var releaseOnReady: (@Sendable (C3ChildInput) -> Void)? = nil
    var readyMarker = Data("C1_HELPER_READY\n".utf8)
    var exitSecondsAfterReady = 5
}
private final class StoreParentStream: Sendable {
    private struct State { var bytes = Data(); var overflow = false; var ready = false }
    private let state = Mutex(State())
    let eof = DispatchSemaphore(value: 0)
    static let limit = 1_048_576
    func attach(_ handle: FileHandle, marker: Data, changed: DispatchSemaphore) {
        handle.readabilityHandler = { [self] file in
            let data = file.availableData
            if data.isEmpty { file.readabilityHandler = nil; eof.signal(); changed.signal(); return }
            state.withLock {
                let room = max(0, Self.limit - $0.bytes.count)
                $0.bytes.append(data.prefix(room)); $0.overflow = $0.overflow || data.count > room
                if !marker.isEmpty { $0.ready = $0.bytes.range(of: marker) != nil }
            }
            changed.signal()
        }
    }
    func value() -> (Data, Bool, Bool) { state.withLock { ($0.bytes, $0.overflow, $0.ready) } }
}
private enum StoreParentStop: Error { case deadline }
enum StoreParentProcessSupport {
    static let cleanupSeconds = 5
    static let eofSeconds = 2
    private static func normalized(_ url: URL) -> String {
        var p = url.standardizedFileURL.path
        if p.hasPrefix("/tmp/") || p.hasPrefix("/var/") { p = "/private" + p }
        return p
    }
    private static func validate(_ root: URL) throws {
        var directory = stat()
        guard normalized(root.deletingLastPathComponent()) == normalized(FileManager.default.temporaryDirectory),
              lstat(root.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0 else { throw StoreParentIssue.unsafeFixture }
        let markers: [(String, String, String)] = [
            ("koe-c1-", ".koe-store-c1-fixture-v1", "c1-isolated-fixture-v1"),
            ("koe-c5-retention-", ".koe-c5-retention-fixture-v1", "c5-isolated-retention-fixture-v1"),
            ("koe-c2-publication-", ".koe-c2-publication-test-v1", "koe-c2-publication-test-v1\n"),
            ("koe-pr46-", ".pr46-synthetic-only", "pr46-synthetic-only\n")
        ]
        guard let marker = markers.first(where: { root.lastPathComponent.hasPrefix($0.0) }) else { throw StoreParentIssue.unsafeFixture }
        let path = root.appendingPathComponent(marker.1)
        let fd = Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw StoreParentIssue.unsafeFixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size == Int64(marker.2.utf8.count),
              try file.read(upToCount: marker.2.utf8.count + 1) == Data(marker.2.utf8) else { throw StoreParentIssue.unsafeFixture }
    }
    private static func stopForUnconfirmedCleanup() -> Never {
        // Do not unwind into fixture deinit while a child/pipe may still use it.
        // Supervisor must stop this run and retain its exact owned descendants.
        FileHandle.standardError.write(Data("STORE_PARENT_CLEANUP_UNCONFIRMED\n".utf8))
        _exit(78) // SETUP/ISOLATION FAILURE, never a behavioral RED or success.
    }
    static func run(_ launch: StoreParentLaunch) async throws -> StoreParentObservation {
        let observation = try await StoreTestBlocking.run { try runBlocking(launch) }
        // Closed diagnostic only: no arguments, paths, PIDs or SQL are printed.
        // Native list/XML still defines each original method/parameter identity.
        let family: String
        switch launch.executable.lastPathComponent {
        case "KoeCLI": family = "cli"
        case "PR46Host": family = "pr46"
        case "sqlite3": family = "sqlite"
        default: family = "testhost"
        }
        print("STORE_PARENT_RETURN family=\(family) workerMain=\(observation.workerWasMainThread) joined=true eof=true")
        return observation
    }
    // Synchronous ONLY on StoreTestBlocking, except the named transaction BUSY
    // witness. That callback must remain inside the uncommitted GRDB transaction.
    static func runBlocking(_ launch: StoreParentLaunch) throws -> StoreParentObservation {
        try validate(launch.sandbox)
        let child = Process(), output = Pipe(), errors = Pipe(), input = Pipe()
        let changed = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        let stdout = StoreParentStream(), stderr = StoreParentStream()
        let marker = launch.killAtReady ?? launch.readyMarker
        let hasInput = launch.holdInput || launch.killAtReady != nil || launch.releaseOnReady != nil
        child.executableURL = launch.executable; child.arguments = launch.arguments
        child.environment = launch.environment
        child.standardOutput = output; child.standardError = errors
        if hasInput { child.standardInput = input } else { child.standardInput = FileHandle.nullDevice }
        stdout.attach(output.fileHandleForReading, marker: marker, changed: changed)
        stderr.attach(errors.fileHandleForReading, marker: Data(), changed: changed)
        child.terminationHandler = { _ in ended.signal(); changed.signal() }
        var started = false, joined = false, streamsEnded = false
        var channel: C3ChildInput?
        defer {
            channel?.close()
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                           output.fileHandleForReading, output.fileHandleForWriting,
                           errors.fileHandleForReading, errors.fileHandleForWriting] { try? handle.close() }
        }
        func joinOwned() {
            guard started, !joined else { return }
            // Process retains the owned live child until its termination event;
            // no raw PID is cached for a delayed kill after successful reaping.
            if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
            guard ended.wait(timeout: .now() + .seconds(cleanupSeconds)) == .success else { stopForUnconfirmedCleanup() }
            joined = true
        }
        func finishStreams() {
            guard started, !streamsEnded else { return }
            let deadline = DispatchTime.now() + .seconds(eofSeconds)
            guard stdout.eof.wait(timeout: deadline) == .success,
                  stderr.eof.wait(timeout: deadline) == .success else { stopForUnconfirmedCleanup() }
            streamsEnded = true
        }
        do {
            try child.run(); started = true
            try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
            try input.fileHandleForReading.close()
            if hasInput { channel = try C3ChildInput(input.fileHandleForWriting) }
            else { try input.fileHandleForWriting.close() }
            // Same original post-launch success/READY window. Worker queueing,
            // cleanup and EOF do not extend or consume the business allowance.
            let deadline = DispatchTime.now() + .seconds(launch.seconds)
            if launch.killAtReady != nil || launch.releaseOnReady != nil {
                while !stdout.value().2 && child.isRunning {
                    if changed.wait(timeout: deadline) != .success { break }
                }
                guard stdout.value().2, child.isRunning else { throw StoreParentIssue.readyMissing }
                if launch.killAtReady != nil {
                    _ = Darwin.kill(child.processIdentifier, SIGKILL)
                } else if let channel { launch.releaseOnReady?(channel) }
                // A voluntary held-CLI release is still inside the original
                // total success window; only deliberate READY-kill scenarios
                // have their separate original/additional exit-confirm budget.
                let exitDeadline = launch.killAtReady != nil
                    ? DispatchTime.now() + .seconds(launch.exitSecondsAfterReady) : deadline
                guard ended.wait(timeout: exitDeadline) == .success else { throw StoreParentStop.deadline }
            } else {
                guard ended.wait(timeout: deadline) == .success else { throw StoreParentStop.deadline }
            }
            joined = true
            channel?.close(); finishStreams()
            let out = stdout.value(), err = stderr.value()
            guard !out.1, !err.1 else { throw StoreParentIssue.outputLimit }
            return .init(status: child.terminationStatus,
                         reason: child.terminationReason == .exit ? .exit : .uncaughtSignal,
                         stdout: out.0, stderr: err.0, pid: child.processIdentifier,
                         workerWasMainThread: Thread.isMainThread)
        } catch {
            joinOwned(); channel?.close(); finishStreams()
            if error is StoreParentStop {
                throw StoreParentIssue.deadline(ready: stdout.value().2, status: child.terminationStatus,
                    reason: child.terminationReason == .exit ? .exit : .uncaughtSignal)
            }
            throw error
        }
    }
}
#endif
