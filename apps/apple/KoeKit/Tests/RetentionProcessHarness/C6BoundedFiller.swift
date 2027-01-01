#if os(macOS)
import Foundation
import Darwin

// Shared by the real experiment and the synthetic self check, so the self check
// exercises the same limits, identity checks and stop decision.
struct C6Identity: Equatable, Sendable {
    let device: dev_t, inode: ino_t
    init(_ value: stat) { device = value.st_dev; inode = value.st_ino }
}
protocol C6Anchor: Sendable {
    var fd: Int32 { get }
    var device: dev_t { get }
    func stillBound() -> Bool
}
// A held directory descriptor plus the pathname it was opened from.
final class C6Directory: C6Anchor {
    let path: String, fd: Int32, identity: C6Identity
    var device: dev_t { identity.device }
    init?(_ path: String) {
        let opened = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); guard opened >= 0 else { return nil }
        var value = stat()
        guard fstat(opened, &value) == 0, value.st_uid == geteuid() else { close(opened); return nil }
        self.path = path; fd = opened; identity = C6Identity(value)
    }
    deinit { close(fd) }
    func stillBound() -> Bool {
        var value = stat(); return lstat(path, &value) == 0 && value.st_mode & S_IFMT == S_IFDIR && C6Identity(value) == identity
    }
}

// `.system` is the only non-simulated instance; no argument selects another one
// for the real experiment.
struct C6WriteCalls: Sendable {
    typealias Write = @Sendable (Int32, UnsafeRawPointer, Int) -> (count: Int, code: Int32)
    let simulated: Bool
    let write: Write
    let sync: @Sendable (Int32) -> Int32 // 0 or errno
    private init(simulated: Bool, write: @escaping Write, sync: @escaping @Sendable (Int32) -> Int32) {
        self.simulated = simulated; self.write = write; self.sync = sync
    }
    static let system = C6WriteCalls(simulated: false, write: { fd, bytes, count in
        let written = Darwin.write(fd, bytes, count); return (written, written < 0 ? errno : 0)
    }, sync: { fsync($0) == 0 ? 0 : errno })
    static func simulated(write: @escaping Write, sync: @escaping @Sendable (Int32) -> Int32 = { _ in 0 }) -> Self {
        .init(simulated: true, write: write, sync: sync)
    }
}
struct C6FillLimits: Sendable {
    let bytes: UInt64, attempts: Int, zeroWrites: Int, interrupts: Int, chunks: [Int]
    static func experiment(volumeBytes: UInt64) -> Self {
        .init(bytes: min(volumeBytes, C6VolumeRules.largestVolume), attempts: 2_048, zeroWrites: 3, interrupts: 8, chunks: [262_144, 4_096])
    }
}
enum C6FillOutcome: String, Encodable, Sendable {
    case notRun, noSpace, budgetExhausted, attemptsExhausted, zeroProgress, interruptedTooOften
    case writeFailed, syncFailed, createRefused, identityChanged, freeSpaceUnknown
}
enum C6CleanupOutcome: String, Encodable, Sendable {
    case notAttempted, notOwned, removed, identityChanged, unlinkFailed, removalUnconfirmed
}
struct C6FillFact: Encodable, Sendable {
    let outcome: C6FillOutcome
    let simulated: Bool
    let realENOSPC: Bool
    let bytesWritten: UInt64
    let attempts: Int
    let shortWrites: Int
    let systemCode: Int32
    let freeBytesWhenFull: UInt64?
    let cleanup: C6CleanupOutcome
    // nil: the next step may run. Anything unexpected ends the whole experiment.
    var stop: String? {
        if outcome != .noSpace { return "fill." + outcome.rawValue }
        return cleanup == .removed ? nil : "cleanup." + cleanup.rawValue
    }
}

final class C6Filler: @unchecked Sendable {
    private let lock = NSLock()
    private let anchor: any C6Anchor, name: String, limits: C6FillLimits, calls: C6WriteCalls
    private var owned: (fd: Int32, identity: C6Identity)?
    private var outcome = C6FillOutcome.notRun, cleanup = C6CleanupOutcome.notAttempted
    private var written: UInt64 = 0, attempts = 0, shortWrites = 0, code: Int32 = 0, free: UInt64?
    init(anchor: any C6Anchor, name: String, limits: C6FillLimits, calls: C6WriteCalls) {
        self.anchor = anchor; self.name = name; self.limits = limits; self.calls = calls
    }
    deinit { if let owned { close(owned.fd) } }

    // Runs at most once. A repeated call only returns the first outcome.
    @discardableResult func fill() -> C6FillOutcome {
        lock.lock(); defer { lock.unlock() }
        if outcome == .notRun, cleanup == .notAttempted { outcome = write() }
        return outcome
    }
    private func write() -> C6FillOutcome {
        guard anchor.stillBound() else { return .identityChanged }
        let fd = openat(anchor.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { code = errno; return .createRefused } // whatever is there was not made here
        var value = stat()
        guard fstat(fd, &value) == 0 else { code = errno; close(fd); return .identityChanged }
        owned = (fd, C6Identity(value))
        guard value.st_dev == anchor.device else { return .identityChanged }
        var bytes = [UInt8](repeating: 0, count: limits.chunks.max() ?? 1); arc4random_buf(&bytes, bytes.count)
        var zeroWrites = 0, interrupts = 0
        // ENOSPC must be returned for every size; the last one proves that not
        // even the smallest write fits.
        for size in limits.chunks {
            var full = false
            while !full {
                guard written < limits.bytes else { return .budgetExhausted }
                guard attempts < limits.attempts else { return .attemptsExhausted }
                guard ownsName() else { return .identityChanged }
                let request = Int(min(UInt64(size), limits.bytes - written)); attempts += 1
                let result = bytes.withUnsafeBytes { calls.write(fd, $0.baseAddress!, request) }
                switch result.count {
                case ..<0:
                    if result.code == EINTR { interrupts += 1; if interrupts >= limits.interrupts { return .interruptedTooOften } }
                    else if result.code == ENOSPC { full = true }
                    else { code = result.code; return .writeFailed }
                case 0: zeroWrites += 1; if zeroWrites >= limits.zeroWrites { return .zeroProgress }
                case 1...request: // a short write carries no error; only a later failure does
                    written += UInt64(result.count); if result.count < request { shortWrites += 1 }
                default: return .writeFailed
                }
            }
        }
        for attempt in 1... {
            let failure = calls.sync(fd); if failure == 0 { break }
            if failure != EINTR || attempt >= limits.interrupts { code = failure; return .syncFailed }
        }
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { code = errno; return .freeSpaceUnknown }
        free = UInt64(info.f_bavail) * UInt64(info.f_bsize); code = ENOSPC
        return .noSpace
    }
    private func ownsName() -> Bool {
        guard let owned, anchor.stillBound() else { return false }
        var held = stat(), named = stat()
        return fstat(owned.fd, &held) == 0 && held.st_nlink == 1 && C6Identity(held) == owned.identity
            && fstatat(anchor.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0
            && named.st_mode & S_IFMT == S_IFREG && C6Identity(named) == owned.identity
    }
    // Removes only the object this instance created. Never truncates, never
    // retries by pathname; after any doubt everything is left where it is.
    @discardableResult func remove() -> C6CleanupOutcome {
        lock.lock(); defer { lock.unlock() }
        guard cleanup == .notAttempted else { return cleanup }
        cleanup = unlink(); return cleanup
    }
    private func unlink() -> C6CleanupOutcome {
        guard let owned else { return .notOwned }
        guard ownsName() else { return .identityChanged }
        guard unlinkat(anchor.fd, name, 0) == 0 else { return .unlinkFailed }
        var held = stat(), named = stat()
        guard fstat(owned.fd, &held) == 0, held.st_nlink == 0,
              fstatat(anchor.fd, name, &named, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return .removalUnconfirmed }
        close(owned.fd); self.owned = nil // the space is released with the last descriptor
        return .removed
    }
    func fact() -> C6FillFact {
        lock.lock(); defer { lock.unlock() }
        return .init(outcome: outcome, simulated: calls.simulated, realENOSPC: outcome == .noSpace && !calls.simulated, bytesWritten: written,
                     attempts: attempts, shortWrites: shortWrites, systemCode: code, freeBytesWhenFull: free, cleanup: cleanup)
    }
}

enum C6Sequence {
    // The first stop reason ends the run; later stages are never started.
    static func run<Stage, Fact>(_ stages: [Stage], _ body: (Stage) async -> (fact: Fact, stop: String?)) async -> (facts: [Fact], stop: String?) {
        var facts: [Fact] = []
        for stage in stages {
            let end = await body(stage); facts.append(end.fact)
            if let stop = end.stop { return (facts, stop) }
        }
        return (facts, nil)
    }
}
#endif
