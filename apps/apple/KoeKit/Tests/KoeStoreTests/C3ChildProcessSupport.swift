#if os(macOS)
import Foundation
import Dispatch
import Darwin

// Test-only values. The actual Process and Pipe objects never leave the worker.
enum C3ChildEnding: Equatable, Sendable { case exited(Int32), signalled(Int32) }
enum C3ChildProcessIssue: Error, Sendable {
    case unsafeFixture, outputLimit, responseUnavailable, stoppedAfterUnconfirmedCleanup
    case cleanupUnconfirmed
    case deadline(ready: Bool, ending: C3ChildEnding)
}
enum C3ChildReason: Equatable, Sendable { case exit, uncaughtSignal }
struct C3ChildObservation: Sendable {
    let ending: C3ChildEnding
    let response: Data
    let stdout: Data
    let stderr: Data
    var terminationStatus: Int32 { switch ending { case .exited(let code), .signalled(let code): code } }
    var terminationReason: C3ChildReason { switch ending { case .exited: .exit; case .signalled: .uncaughtSignal } }
}
struct C3ChildObserver: Sendable {
    var ready: (@Sendable (C3ChildInput) -> Void)? = nil
    var waitEntered: (@Sendable () -> Void)? = nil
    var waitEnded: (@Sendable (Bool) -> Void)? = nil
    var ending: (@Sendable (C3ChildEnding) -> Void)? = nil
    var cleaned: (@Sendable () -> Void)? = nil
}
struct C3ChildLaunch: Sendable {
    let executable: URL
    let sandbox: URL
    let request: URL
    let response: URL
    let requestData: Data
    var holdInput = false // only existing CLI hold fixtures; ordinary readers false
    var observer: C3ChildObserver? = nil
}

// A synchronized one-byte stdin channel, not a transferable Process/Pipe.
final class C3ChildInput: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    init(_ handle: FileHandle) throws {
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw C3ChildProcessIssue.unsafeFixture }
        self.handle = handle
    }
    func release() throws {
        lock.lock(); defer { lock.unlock() }
        guard let handle else { return }
        try handle.write(contentsOf: Data([10]))
        try handle.close(); self.handle = nil
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle?.close(); handle = nil
    }
}
final class C3ChildStream: @unchecked Sendable {
    static let limit = 1_048_576
    private let lock = NSLock()
    private var bytes = Data(), overflow = false, announced = false
    let eof = DispatchSemaphore(value: 0)
    func attach(_ handle: FileHandle, ready: (@Sendable () -> Void)? = nil) {
        handle.readabilityHandler = { [self] file in
            let data = file.availableData
            if data.isEmpty { file.readabilityHandler = nil; eof.signal(); return }
            lock.lock()
            let room = max(0, Self.limit - bytes.count)
            bytes.append(data.prefix(room)); overflow = overflow || data.count > room
            let firstReady = !announced && bytes.range(of: Data("C1_HELPER_READY\n".utf8)) != nil
            if firstReady { announced = true }
            lock.unlock()
            if firstReady { ready?() }
        }
    }
    func value() -> (Data, Bool, Bool) { lock.lock(); defer { lock.unlock() }; return (bytes, overflow, announced) }
}
private final class C3ChildFence: @unchecked Sendable {
    private let lock = NSLock()
    private var poisoned = false
    func check() throws { lock.lock(); defer { lock.unlock() }; if poisoned { throw C3ChildProcessIssue.stoppedAfterUnconfirmedCleanup } }
    func poison() { lock.lock(); poisoned = true; lock.unlock() }
}
enum C3ChildProcessSupport {
    static let businessSeconds = 5, cleanupSeconds = 5, pipeSeconds = 2
    private static let fence = C3ChildFence()
    static func ensureAvailable() throws { try fence.check() }
    private static func normalized(_ url: URL) -> String {
        var p = url.standardizedFileURL.path
        if p.hasPrefix("/var/") || p.hasPrefix("/tmp/") { p = "/private" + p }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
    static func validateFixture(_ sandbox: URL) throws -> (dev_t, ino_t) {
        var info = stat(), marker = stat()
        let mark = sandbox.appendingPathComponent(".koe-store-c1-fixture-v1")
        guard normalized(sandbox.deletingLastPathComponent()) == normalized(FileManager.default.temporaryDirectory),
              sandbox.lastPathComponent.hasPrefix("koe-c1-"), lstat(sandbox.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              lstat(mark.path, &marker) == 0, marker.st_mode & S_IFMT == S_IFREG,
              marker.st_uid == geteuid(), marker.st_nlink == 1, marker.st_size == 22,
              try Data(contentsOf: mark) == Data("c1-isolated-fixture-v1".utf8) else { throw C3ChildProcessIssue.unsafeFixture }
        return (info.st_dev, info.st_ino)
    }
    // A failed reap/EOF is never success. Quarantine before the parent fixture's
    // ordinary deinit can remove its original pathname, then poison all C3 work.
    static func isolate(_ sandbox: URL, identity: (dev_t, ino_t)) throws -> Never {
        fence.poison()
        var now = stat()
        let destination = sandbox.deletingLastPathComponent().appendingPathComponent("koe-c1-quarantined-" + UUID().uuidString)
        guard lstat(sandbox.path, &now) == 0, now.st_dev == identity.0, now.st_ino == identity.1,
              renamex_np(sandbox.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            // Catastrophic setup failure, NOT RED: prevent fixture deinit and any
            // later test from running. Root supervisor must retain/clean its own
            // recorded process descendants. Never count this exit as detection.
            FileHandle.standardError.write(Data("C3_CHILD_ISOLATION_UNCONFIRMED\n".utf8)); _exit(78)
        }
        throw C3ChildProcessIssue.cleanupUnconfirmed
    }
    private static func response(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw C3ChildProcessIssue.responseUnavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == geteuid(), s.st_nlink == 1,
              s.st_size > 0, s.st_size <= Int64(C3ChildStream.limit) else { throw C3ChildProcessIssue.responseUnavailable }
        let data = try file.read(upToCount: C3ChildStream.limit + 1) ?? Data()
        guard data.count == Int(s.st_size) else { throw C3ChildProcessIssue.responseUnavailable }
        return data
    }
    // Call only inside StoreTestBlocking.run (or the separate test sentinel's
    // dedicated thread). Never nest run inside its own bounded worker slot.
    static func runBlocking(_ launch: C3ChildLaunch) throws -> C3ChildObservation {
        try fence.check()
        let identity = try validateFixture(launch.sandbox)
        guard normalized(launch.request.deletingLastPathComponent()) == normalized(launch.sandbox),
              normalized(launch.response.deletingLastPathComponent()) == normalized(launch.sandbox),
              launch.request != launch.response else { throw C3ChildProcessIssue.unsafeFixture }
        try launch.requestData.write(to: launch.request, options: .withoutOverwriting)
        let child = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
        let stdin = launch.holdInput ? Pipe() : nil
        let input = try stdin.map { try C3ChildInput($0.fileHandleForWriting) }
        let stdout = C3ChildStream(), stderr = C3ChildStream()
        stdout.attach(output.fileHandleForReading, ready: { if let input { launch.observer?.ready?(input) } })
        stderr.attach(errors.fileHandleForReading)
        child.executableURL = launch.executable
        child.arguments = ["--store-test-v1", launch.sandbox.path, launch.request.path, launch.response.path]
        child.standardOutput = output; child.standardError = errors
        if let stdin { child.standardInput = stdin }
        child.terminationHandler = { _ in ended.signal() }
        var started = false, reaped = false, cleanupFailed = false
        defer {
            input?.close()
            output.fileHandleForReading.readabilityHandler = nil; errors.fileHandleForReading.readabilityHandler = nil
            try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close()
            try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
        }
        do {
            try child.run(); started = true
            try stdin?.fileHandleForReading.close()
            try output.fileHandleForWriting.close(); try errors.fileHandleForWriting.close()
            // Same original origin: immediately before completion wait, after
            // launch and parent writer closure. Queue admission is not charged.
            launch.observer?.waitEntered?()
            let completed = ended.wait(timeout: .now() + .seconds(businessSeconds)) == .success
            launch.observer?.waitEnded?(completed)
            if !completed {
                if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) } // exact owned child only
                input?.close()
                guard ended.wait(timeout: .now() + .seconds(cleanupSeconds)) == .success else { cleanupFailed = true; try isolate(launch.sandbox, identity: identity) }
            }
            reaped = true
            let ending: C3ChildEnding = child.terminationReason == .exit ? .exited(child.terminationStatus) : .signalled(child.terminationStatus)
            launch.observer?.ending?(ending)
            let eofDeadline = DispatchTime.now() + .seconds(pipeSeconds)
            guard stdout.eof.wait(timeout: eofDeadline) == .success, stderr.eof.wait(timeout: eofDeadline) == .success else { try isolate(launch.sandbox, identity: identity) }
            let (out, outOverflow, ready) = stdout.value(), (err, errOverflow, _) = stderr.value()
            launch.observer?.cleaned?()
            if !completed { throw C3ChildProcessIssue.deadline(ready: ready, ending: ending) }
            guard !outOverflow, !errOverflow else { throw C3ChildProcessIssue.outputLimit }
            return C3ChildObservation(ending: ending, response: try response(launch.response), stdout: out, stderr: err)
        } catch {
            if started && !reaped && !cleanupFailed {
                if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
                input?.close()
                guard ended.wait(timeout: .now() + .seconds(cleanupSeconds)) == .success else { cleanupFailed = true; try isolate(launch.sandbox, identity: identity) }
            }
            throw error
        }
    }
}
#endif

#if os(macOS)
// Long-lived negative-control child, like PR62's C1Holder: its own serial
// executor owns Process/Pipe throughout. It never occupies a bounded run slot.
actor C3HeldCLI {
    private nonisolated let queue = DispatchSerialQueue(label: "koe.c3.held-cli")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private struct Session {
        let launch: C3ChildLaunch
        let identity: (dev_t, ino_t)
        let child: Process
        let stdin: Pipe, stdout: Pipe, stderr: Pipe
        let input: C3ChildInput
        let out: C3ChildStream, err: C3ChildStream
        let ended: DispatchSemaphore
    }
    private var session: Session?
    func start(_ launch: C3ChildLaunch) throws {
        guard session == nil else { throw C3ChildProcessIssue.unsafeFixture }
        try C3ChildProcessSupport.ensureAvailable()
        let identity = try C3ChildProcessSupport.validateFixture(launch.sandbox)
        try launch.requestData.write(to: launch.request, options: .withoutOverwriting)
        let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let input = try C3ChildInput(stdin.fileHandleForWriting), out = C3ChildStream(), err = C3ChildStream()
        let ready = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        out.attach(stdout.fileHandleForReading, ready: { ready.signal() }); err.attach(stderr.fileHandleForReading)
        child.executableURL = launch.executable
        child.arguments = ["--store-test-v1", launch.sandbox.path, launch.request.path, launch.response.path]
        child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
        child.terminationHandler = { _ in ended.signal(); ready.signal() }
        try child.run()
        session = Session(launch: launch, identity: identity, child: child, stdin: stdin, stdout: stdout, stderr: stderr,
            input: input, out: out, err: err, ended: ended)
        do {
            try stdin.fileHandleForReading.close(); try stdout.fileHandleForWriting.close(); try stderr.fileHandleForWriting.close()
            guard ready.wait(timeout: .now() + .seconds(5)) == .success, out.value().2, child.isRunning else {
                throw C3ChildProcessIssue.responseUnavailable
            }
        } catch {
            _ = try stop()
            throw error
        }
    }
    func alive() -> Bool { session?.child.isRunning == true }
    func finish() throws -> C3ChildEnding { try terminate(release: true) }
    func stop() throws -> C3ChildEnding { try terminate(release: false) }
    private func terminate(release: Bool) throws -> C3ChildEnding {
        guard let s = session else { throw C3ChildProcessIssue.unsafeFixture }
        if release { try s.input.release() }
        else { s.input.close(); if s.child.isRunning { Darwin.kill(s.child.processIdentifier, SIGKILL) } }
        if s.ended.wait(timeout: .now() + .seconds(5)) != .success {
            if s.child.isRunning { Darwin.kill(s.child.processIdentifier, SIGKILL) }
            guard s.ended.wait(timeout: .now() + .seconds(C3ChildProcessSupport.cleanupSeconds)) == .success else {
                session = nil
                try C3ChildProcessSupport.isolate(s.launch.sandbox, identity: s.identity)
            }
        }
        let deadline = DispatchTime.now() + .seconds(C3ChildProcessSupport.pipeSeconds)
        guard s.out.eof.wait(timeout: deadline) == .success, s.err.eof.wait(timeout: deadline) == .success else {
            session = nil
            try C3ChildProcessSupport.isolate(s.launch.sandbox, identity: s.identity)
        }
        let result: C3ChildEnding = s.child.terminationReason == .exit ? .exited(s.child.terminationStatus) : .signalled(s.child.terminationStatus)
        s.input.close(); s.stdout.fileHandleForReading.readabilityHandler = nil; s.stderr.fileHandleForReading.readabilityHandler = nil
        try? s.stdout.fileHandleForReading.close(); try? s.stderr.fileHandleForReading.close(); session = nil
        return result
    }
}
#endif
