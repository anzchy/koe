#if os(macOS)
import Foundation
import Darwin
import Dispatch
@testable import KoeStore

// Reuses the actual test bundle/self-child launch convention and the existing
// marked C4ProcessFixture. No new executable target, fixture product or sleep
// is used to infer a durable/runtime boundary.
enum RuntimeCustodySetup: Error { case runnerMissing, badFixture, missedReady, timeout, childFailed }
private struct RuntimeCustodyRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case holdClosedActivity, reserve }
    let action: Action
    let root: ManagedLibraryRoot
    let reply: String
}
struct RuntimeCustodyReply: Codable, Sendable {
    let reserved: Bool
    let issue: StoreIssue?
}
fileprivate final class RuntimeCustodyCapture: @unchecked Sendable {
    let lock = NSLock()
    private var data = Data(), matched = false
    func append(_ value: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(value)
        if data.range(of: Data("RUNTIME_CUSTODY_PINNED\n".utf8)) != nil { matched = true }
        if data.count > 1024 { data = Data(data.suffix(1024)) }
    }
    func ready() -> Bool { lock.lock(); defer { lock.unlock() }; return matched }
}
private final class RuntimeCustodyBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var poisoned = false
    func check() throws { lock.lock(); defer { lock.unlock() }; if poisoned { throw RuntimeCustodySetup.timeout } }
    func poison() { lock.lock(); poisoned = true; lock.unlock() }
}
final class RuntimeCustodyRunning: @unchecked Sendable {
    fileprivate let process: Process, input: Pipe, output: Pipe
    fileprivate let ended: DispatchSemaphore, ready: DispatchSemaphore
    fileprivate let capture: RuntimeCustodyCapture
    fileprivate var reaped = false // parent worker only
    fileprivate init(process: Process, input: Pipe, output: Pipe, ended: DispatchSemaphore, ready: DispatchSemaphore, capture: RuntimeCustodyCapture) {
        self.process = process; self.input = input; self.output = output
        self.ended = ended; self.ready = ready; self.capture = capture
    }
}
enum RuntimeCustodyChild {
    private static let variable = "KOE_RUNTIME_CUSTODY_TEST_REQUEST"
    private static let worker = DispatchQueue(label: "koe.runtime-custody-test-parent")
    private static let budget = RuntimeCustodyBudget()
    private static let seconds = 30
    private static func work<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) } }
        }
    }
    private static func read(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RuntimeCustodySetup.badFixture }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= Int64(limit) else { throw RuntimeCustodySetup.badFixture }
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == Int(info.st_size) else { throw RuntimeCustodySetup.badFixture }
        return bytes
    }
    private static func start(_ action: RuntimeCustodyRequest.Action, fixture: C4ProcessFixture) throws -> (RuntimeCustodyRunning, URL) {
        try budget.check()
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--test-bundle-path"), args.indices.contains(flag + 1) else { throw RuntimeCustodySetup.runnerMissing }
        let name = "runtime-reply-" + UUID().uuidString + ".json"
        let request = fixture.sandbox.appendingPathComponent("runtime-request-" + UUID().uuidString + ".json")
        try JSONEncoder().encode(RuntimeCustodyRequest(action: action, root: fixture.root, reply: name)).write(to: request, options: .withoutOverwriting)
        let process = Process(), input = Pipe(), output = Pipe(), ended = DispatchSemaphore(value: 0), ready = DispatchSemaphore(value: 0), capture = RuntimeCustodyCapture()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = ["--test-bundle-path", args[flag + 1], "--filter", "LibraryRuntimeCustodyTests", args[flag + 1], "--testing-library", "swift-testing"]
        // Keep the parent's actual temp root and known runner loader paths.
        // No general environment/credential forwarding or values in diagnostics.
        var environment = [variable: request.path, "SWIFT_BACKTRACE": "enable=no"]
        for key in ["TMPDIR", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH", "__XCODE_BUILT_PRODUCTS_DIR_PATHS"] {
            if let value = ProcessInfo.processInfo.environment[key] { environment[key] = value }
        }
        process.environment = environment
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData; capture.append(bytes)
            if capture.ready() || bytes.isEmpty { ready.signal() }
            if bytes.isEmpty { handle.readabilityHandler = nil }
        }
        process.terminationHandler = { _ in ended.signal(); ready.signal() }
        try process.run()
        try input.fileHandleForReading.close(); try output.fileHandleForWriting.close()
        return (RuntimeCustodyRunning(process: process, input: input, output: output, ended: ended, ready: ready, capture: capture), fixture.sandbox.appendingPathComponent(name))
    }
    private static func stop(_ child: RuntimeCustodyRunning) throws {
        if child.reaped { return }
        if child.process.isRunning { Darwin.kill(child.process.processIdentifier, SIGKILL) }
        guard child.ended.wait(timeout: .now() + 5) == .success else { budget.poison(); throw RuntimeCustodySetup.timeout }
        child.reaped = true
        child.output.fileHandleForReading.readabilityHandler = nil
        try? child.input.fileHandleForWriting.close()
    }
    static func hold(_ fixture: C4ProcessFixture) async throws -> RuntimeCustodyRunning {
        try await work {
            let (child, _) = try start(.holdClosedActivity, fixture: fixture)
            guard child.ready.wait(timeout: .now() + .seconds(seconds)) == .success,
                  child.capture.ready(), child.process.isRunning else { try stop(child); throw RuntimeCustodySetup.missedReady }
            return child
        }
    }
    static func killAndReap(_ child: RuntimeCustodyRunning) async throws {
        try await work {
            try stop(child)
            guard child.process.terminationReason == .uncaughtSignal, child.process.terminationStatus == SIGKILL else { throw RuntimeCustodySetup.childFailed }
        }
    }
    static func reserve(_ fixture: C4ProcessFixture) async throws -> RuntimeCustodyReply {
        try await work {
            let (child, reply) = try start(.reserve, fixture: fixture)
            guard child.ended.wait(timeout: .now() + .seconds(seconds)) == .success else { try stop(child); throw RuntimeCustodySetup.timeout }
            child.reaped = true
            child.output.fileHandleForReading.readabilityHandler = nil
            try? child.input.fileHandleForWriting.close()
            guard child.process.terminationReason == .exit,
                  child.process.terminationStatus == 0 || child.process.terminationStatus == 2 else { throw RuntimeCustodySetup.childFailed }
            return try JSONDecoder().decode(RuntimeCustodyReply.self, from: read(reply, limit: 4096))
        }
    }
    // First statement of each test. Parent has no request; selected child never
    // returns to any test body. Malformed/setup/early exit is not behavior RED.
    static func performIfRequested() async {
        guard let path = ProcessInfo.processInfo.environment[variable] else { return }
        alarm(UInt32(seconds + 10))
        do {
            let input = URL(fileURLWithPath: path), sandbox = input.deletingLastPathComponent()
            var info = stat()
            guard sandbox.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
                  sandbox.lastPathComponent.hasPrefix(C4ProcessFixture.prefix), lstat(sandbox.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                  try read(sandbox.appendingPathComponent(C4ProcessFixture.markerName), limit: 128) == Data(C4ProcessFixture.markerText.utf8) else { _exit(64) }
            let request = try JSONDecoder().decode(RuntimeCustodyRequest.self, from: read(input, limit: 16_384))
            guard request.root.location.standardizedFileURL.path == sandbox.appendingPathComponent("library").path,
                  request.reply.hasPrefix("runtime-reply-"), !request.reply.contains("/"), request.reply.hasSuffix(".json") else { _exit(64) }
            switch request.action {
            case .holdClosedActivity:
                let library = try await KoeLibrary.open(.openExisting(request.root))
                let owner = try await library.taskJournalRuntimeOwner()
                let activity = try await library.beginTaskJournalActivity(owner: owner)
                await library.close()
                FileHandle.standardOutput.write(Data("RUNTIME_CUSTODY_PINNED\n".utf8))
                // Real pipe rendezvous, not a sleep-based readiness inference.
                _ = try FileHandle.standardInput.read(upToCount: 1)
                withExtendedLifetime((library, owner, activity)) { _exit(4) }
            case .reserve:
                var issue: StoreIssue?, success = false
                do {
                    let library = try await KoeLibrary.open(.openExisting(request.root))
                    do {
                        let owner = try await library.taskJournalRuntimeOwner()
                        let reservation = try await library.reserveTaskJournalQuiescence(owner: owner)
                        success = true
                        try await library.cancelTaskJournalQuiescence(reservation, owner: owner)
                    } catch { await library.close(); throw error }
                    await library.close()
                } catch { issue = error as? StoreIssue ?? .storageUnavailable }
                try JSONEncoder().encode(RuntimeCustodyReply(reserved: success, issue: issue)).write(to: sandbox.appendingPathComponent(request.reply), options: .withoutOverwriting)
                _exit(issue == nil ? 0 : 2)
            }
        } catch { _exit(4) }
    }
}
#endif
