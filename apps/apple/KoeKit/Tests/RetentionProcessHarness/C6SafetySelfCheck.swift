#if os(macOS)
import Foundation
import Darwin

// Synthetic checks in a marked temporary directory: at most a few KiB per case,
// no volume and no library. Every write here is `.simulated`, so a result can
// never claim real ENOSPC, and this command cannot reach the real experiment.
// It reports facts only; C6HarnessSafetyTests holds the independent expectations.
private struct C6SafetyCase: Encodable { let fill: C6FillFact, stop: String?, stagesStarted: Int }
private struct C6SafetyReport: Encodable {
    let schema: String, evidence: String
    let fills: [String: C6SafetyCase], volumes: [String: String], markers: [String: Bool], outputs: [String: String]
}
private final class C6Script: @unchecked Sendable {
    enum Step { case full, half, one, zero, fail(Int32) }
    private let lock = NSLock()
    private var steps: [Step], hook: (@Sendable () -> Void)?
    init(_ steps: [Step], afterFirstWrite hook: (@Sendable () -> Void)? = nil) { self.steps = steps; self.hook = hook }
    // The last step repeats, so only the limits under test can end a case.
    func write(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> (count: Int, code: Int32) {
        lock.lock(); defer { lock.unlock() }
        let step = steps.count > 1 ? steps.removeFirst() : steps[0], size: Int
        switch step {
        case .fail(let code): return (-1, code)
        case .zero: return (0, ENOSPC) // stale code: must not be read as a failure
        case .full: size = count
        case .half: size = max(1, count / 2)
        case .one: size = 1
        }
        let written = Darwin.write(fd, bytes, size); hook?(); hook = nil
        return (written, ENOSPC)       // stale code after a positive result
    }
}

enum C6SafetySelfCheck {
    static let marker = ".koe-c6-selfcheck-v1", markerBytes = Data("koe-c6-selfcheck-v1\n".utf8)
    private static let limits = C6FillLimits(bytes: 16_384, attempts: 64, zeroWrites: 3, interrupts: 8, chunks: [4_096, 512])
    private static let sentinel = Data("not-created-by-the-filler".utf8)

    static func run(sandbox path: String, output: String) async throws -> Int32 {
        let url = URL(fileURLWithPath: path, isDirectory: true), temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var value = stat()
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().path == temporary.path, url.lastPathComponent.hasPrefix("koe-c6-selfcheck-"),
              let directory = C6Directory(path), fstat(directory.fd, &value) == 0, value.st_mode & 0o777 == 0o700,
              c6MarkerIdentity(directory.fd, marker, markerBytes) != nil,
              try FileManager.default.contentsOfDirectory(atPath: path) == [marker] else { throw C6Refusal.sandbox }
        let report = try C6ReportFile.check(output)
        guard report.parent.identity == directory.identity else { throw C6Refusal.outputParent }
        try report.create()
        let result = C6SafetyReport(schema: "koe-c6-selfcheck-v1", evidence: "simulated", fills: try await fills(url), volumes: volumes(),
                                    markers: try markers(url), outputs: try outputs(url))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard report.write(try encoder.encode(result)) else { return 1 }
        C6ControlledSpaceHarness.say("C6_SELFCHECK_FACTS_WRITTEN", to: .standardOutput); return 0
    }

    private static func fills(_ root: URL) async throws -> [String: C6SafetyCase] {
        var result: [String: C6SafetyCase] = [:]
        // `prepare` runs before the first filler, `between` after each fill and before its cleanup.
        func add(_ name: String, _ script: C6Script, sync: Int32 = 0, prepare: (URL) throws -> Void = { _ in }, between: (URL) throws -> Void = { _ in }) async throws {
            let url = root.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { try makeDirectory(url) }
            guard let directory = C6Directory(url.path) else { throw C6Refusal.sandbox }
            try prepare(url)
            var failure: (any Error)?
            let end = await C6Sequence.run(["first", "second"]) { stage in
                let filler = C6Filler(anchor: directory, name: "filler-" + stage, limits: limits,
                                      calls: .simulated(write: { script.write($0, $1, $2) }, sync: { _ in sync }))
                filler.fill()
                do { try between(url) } catch { failure = error }
                filler.remove(); let fact = filler.fact(); return (fact: fact, stop: fact.stop)
            }
            if let failure { throw failure }
            result[name] = .init(fill: end.facts[0], stop: end.stop, stagesStarted: end.facts.count)
        }
        try await add("simulatedFull", C6Script([.full, .half, .fail(ENOSPC)]))
        try await add("budget", C6Script([.full]))
        try await add("shortWrites", C6Script([.half]))
        try await add("tinyWrites", C6Script([.one]))
        try await add("zeroProgress", C6Script([.zero]))
        try await add("interrupted", C6Script([.fail(EINTR)]))
        try await add("ioError", C6Script([.full, .fail(EIO)]))
        try await add("ioErrorAfterFull", C6Script([.fail(ENOSPC), .fail(EIO)]))
        try await add("syncIOError", C6Script([.full, .fail(ENOSPC)]), sync: EIO)
        try await add("syncNoSpace", C6Script([.full, .fail(ENOSPC)]), sync: ENOSPC)
        try await add("syncInterrupted", C6Script([.full, .fail(ENOSPC)]), sync: EINTR)
        try await add("existingFile", C6Script([.full]), prepare: { try sentinel.write(to: $0.appendingPathComponent("filler-first")) })
        try await add("existingLink", C6Script([.full]), prepare: {
            try sentinel.write(to: $0.appendingPathComponent("target"))
            try FileManager.default.createSymbolicLink(at: $0.appendingPathComponent("filler-first"), withDestinationURL: $0.appendingPathComponent("target"))
        })
        let full: [C6Script.Step] = [.full, .fail(ENOSPC)]
        try await add("replacedBeforeCleanup", C6Script(full), between: {
            try FileManager.default.moveItem(at: $0.appendingPathComponent("filler-first"), to: $0.appendingPathComponent("moved"))
            try sentinel.write(to: $0.appendingPathComponent("filler-first"))
        })
        try await add("linkedBeforeCleanup", C6Script(full), between: {
            try FileManager.default.linkItem(at: $0.appendingPathComponent("filler-first"), to: $0.appendingPathComponent("second-name"))
        })
        let denied = root.appendingPathComponent("cleanupDenied")
        try await add("cleanupDenied", C6Script(full), between: { guard chmod($0.path, 0o500) == 0 else { throw C6Refusal.sandbox } })
        guard chmod(denied.path, 0o700) == 0 else { throw C6Refusal.sandbox }
        let swapped = root.appendingPathComponent("directoryReplaced"), away = root.appendingPathComponent("directoryReplaced-moved")
        try await add("directoryReplaced", C6Script([.full], afterFirstWrite: {
            // A failed setup leaves the expected files absent, which the test reports.
            guard rename(swapped.path, away.path) == 0, mkdir(swapped.path, 0o700) == 0 else { return }
            try? sentinel.write(to: swapped.appendingPathComponent("filler-first"))
        }))
        return result
    }

    private static func volumes() -> [String: String] {
        let good = C6VolumeFacts(path: "/synthetic/mount", mountedOn: "/synthetic/mount", source: "/dev/disk9s1", kind: "apfs", rootFileSystem: false,
            readOnly: false, bytes: 48 * 1_048_576, device: 90, outputDevice: 30, systemDevices: [10, 30], systemSources: ["/dev/disk3s1s1", "/dev/disk3s5"])
        var result: [String: String] = [:]
        func add(_ name: String, expected: String = "/dev/disk9s1", _ change: (inout C6VolumeFacts) -> Void) {
            var facts = good; change(&facts)
            result[name] = C6VolumeRules.refusal(facts, expectedSource: expected)?.rawValue ?? "accepted"
        }
        add("good") { _ in }
        add("largestAllowed") { $0.bytes = 67_108_864 }
        add("oneByteTooLarge") { $0.bytes = 67_108_865 }
        add("overflowedSize") { $0.bytes = .max }
        add("rootFileSystem") { $0.rootFileSystem = true }
        add("systemDevice") { $0.device = 30; $0.outputDevice = 40 }
        add("notMountPoint") { $0.mountedOn = "/synthetic" }
        add("otherImage", expected: "/dev/disk8s1") { _ in }
        add("networkSource", expected: "//server/share") { $0.source = "//server/share" }
        add("systemContainer", expected: "/dev/disk3s9") { $0.source = "/dev/disk3s9" }
        add("similarDiskNumber", expected: "/dev/disk31s1") { $0.source = "/dev/disk31s1" }
        add("wrongFileSystem") { $0.kind = "smbfs" }
        add("readOnly") { $0.readOnly = true }
        add("reportOnVolume") { $0.outputDevice = 90 }
        return result
    }

    private static func markers(_ root: URL) throws -> [String: Bool] {
        var result: [String: Bool] = [:]
        for name in ["exact", "missing", "wrongBytes", "longer", "shorter", "link", "twoNames", "pipe", "directory"] {
            let url = root.appendingPathComponent("marker-" + name), file = url.appendingPathComponent(C6Volume.marker)
            try makeDirectory(url)
            switch name {
            case "exact": try C6Volume.markerBytes.write(to: file)
            case "wrongBytes": try Data(repeating: 65, count: C6Volume.markerBytes.count).write(to: file)
            case "longer": try (C6Volume.markerBytes + Data([10])).write(to: file)
            case "shorter": try C6Volume.markerBytes.dropLast().write(to: file)
            case "link":
                try C6Volume.markerBytes.write(to: url.appendingPathComponent("real"))
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: url.appendingPathComponent("real"))
            case "twoNames": try C6Volume.markerBytes.write(to: file); try FileManager.default.linkItem(at: file, to: url.appendingPathComponent("other"))
            case "pipe": guard mkfifo(file.path, 0o600) == 0 else { throw C6Refusal.sandbox }
            case "directory": try makeDirectory(file)
            default: break
            }
            guard let directory = C6Directory(url.path) else { throw C6Refusal.sandbox }
            result[name] = c6MarkerIdentity(directory.fd, C6Volume.marker, C6Volume.markerBytes) != nil
        }
        return result
    }
    private static func outputs(_ root: URL) throws -> [String: String] {
        let url = root.appendingPathComponent("output"), shared = root.appendingPathComponent("output-shared"), link = root.appendingPathComponent("output-link")
        try makeDirectory(url); try makeDirectory(shared); guard chmod(shared.path, 0o777) == 0 else { throw C6Refusal.sandbox }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try sentinel.write(to: url.appendingPathComponent("existing"))
        try FileManager.default.createSymbolicLink(at: url.appendingPathComponent("dangling"), withDestinationURL: url.appendingPathComponent("absent"))
        func check(_ path: String) -> String {
            do { _ = try C6ReportFile.check(path); return "accepted" } catch { return (error as? C6Refusal)?.rawValue ?? "unexpected" }
        }
        return ["fresh": check(url.path + "/new"), "existing": check(url.path + "/existing"), "danglingLink": check(url.path + "/dangling"),
                "linkedParent": check(link.path + "/new"), "sharedParent": check(shared.path + "/new"), "missingParent": check(root.path + "/nowhere/new"),
                "relative": check("new"), "noName": check(url.path + "/")]
    }
    private static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
}
#endif
