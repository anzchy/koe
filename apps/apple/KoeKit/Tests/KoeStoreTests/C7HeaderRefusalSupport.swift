#if os(macOS)
import Foundation
import Darwin
import Dispatch
@testable import KoeStore

// Runs one public entry point in a second copy of the test process. A trap
// there ends only that child, and the parent sees how it ended.
enum C7HeaderChild {
    enum Entry: String, Codable { case open, inspect }
    enum Ending: Equatable { case exited(Int32), signalled(Int32) }
    struct Reply: Codable, Equatable {
        var issue: StoreIssue?
        var condition: LibraryCondition?
        var writable: Bool?
    }
    struct Outcome {
        let ending: Ending
        let reachedEntry: Bool
        let reply: Reply?
    }
    static let opened: Int32 = 0, inspected: Int32 = 0, refused: Int32 = 2, badRequest: Int32 = 64

    private static let variable = "KOE_C7_HEADER_CHILD"
    private struct Request: Codable {
        let entry: Entry
        let root: ManagedLibraryRoot
        let reached: URL
        let reply: URL
    }

    // First statement of every test in the suite. In the parent it does
    // nothing. In a child it never returns, so a serialized suite runs once.
    static func performIfRequested() async {
        guard let text = ProcessInfo.processInfo.environment[variable] else { return }
        alarm(25) // bounds the child even if its parent has gone
        guard let request = try? JSONDecoder().decode(Request.self, from: Data(text.utf8)), isFixture(request) else { _exit(badRequest) }
        guard (try? Data(request.entry.rawValue.utf8).write(to: request.reached, options: .withoutOverwriting)) != nil else { _exit(badRequest) }
        var reply = Reply(), code = refused
        switch request.entry {
        case .open:
            do {
                let library = try await KoeLibrary.open(.openExisting(request.root))
                await library.close()
                code = opened
            } catch { reply.issue = error as? StoreIssue }
        case .inspect:
            let report = await LibraryRecovery.inspect(request.root)
            reply.condition = report.condition; reply.writable = report.writable
            code = inspected
        }
        guard let data = try? JSONEncoder().encode(reply),
              (try? data.write(to: request.reply, options: .withoutOverwriting)) != nil else { _exit(badRequest) }
        _exit(code)
    }
    private static func isFixture(_ request: Request) -> Bool {
        let sandbox = request.root.location.deletingLastPathComponent()
        return sandbox.lastPathComponent.hasPrefix("koe-c5-retention-")
            && request.reached.deletingLastPathComponent().path == sandbox.path && request.reply.deletingLastPathComponent().path == sandbox.path
            && FileManager.default.fileExists(atPath: sandbox.appendingPathComponent(".koe-c5-retention-fixture-v1").path)
    }

    // Missing helper, launch failure, bad request and deadline all throw: they
    // are setup faults and never count as the behaviour under test.
    static func run(_ entry: Entry, _ fixture: C5RetentionFixture) async throws -> Outcome {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--test-bundle-path"), arguments.indices.contains(flag + 1) else { throw C7Setup.helperMissing }
        let name = UUID().uuidString
        let request = Request(entry: entry, root: fixture.root, reached: fixture.sandbox.appendingPathComponent(name + ".reached"),
                              reply: fixture.sandbox.appendingPathComponent(name + ".reply.json"))
        let childArguments = ["--test-bundle-path", arguments[flag + 1], "--filter", "C7HeaderRefusalTests", arguments[flag + 1], "--testing-library", "swift-testing"]
        let environment = ProcessInfo.processInfo.environment.merging(
            [variable: String(decoding: try JSONEncoder().encode(request), as: UTF8.self), "SWIFT_BACKTRACE": "enable=no"]) { $1 }
        return try await StoreTestBlocking.run {
            try launchAndWait(request, executable: URL(fileURLWithPath: arguments[0]), arguments: childArguments, environment: environment)
        }
    }
    private static func launchAndWait(_ request: Request, executable: URL, arguments: [String], environment: [String: String]) throws -> Outcome {
        let child = Process(), ended = DispatchSemaphore(value: 0)
        child.executableURL = executable; child.arguments = arguments; child.environment = environment
        child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        child.terminationHandler = { _ in ended.signal() }
        try child.run()
        guard ended.wait(timeout: .now() + 20) == .success else {
            if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) } // only this child
            _ = ended.wait(timeout: .now() + 5)
            throw C7Setup.childNotReady
        }
        let status = child.terminationStatus
        let ending: Ending = child.terminationReason == .uncaughtSignal ? .signalled(status) : .exited(status)
        guard ending != .exited(badRequest), ending != .signalled(SIGKILL), ending != .signalled(SIGALRM) else { throw C7Setup.childNotReady }
        let reply = (try? Data(contentsOf: request.reply)).flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }
        return Outcome(ending: ending, reachedEntry: (try? Data(contentsOf: request.reached)) == Data(request.entry.rawValue.utf8), reply: reply)
    }
}

// Physically sound changes to the applied-migration table of a real upgraded
// library. c7EditIntact proves the file still passes SQLite's own checks.
enum C7LedgerFault: String, CaseIterable, Sendable {
    case valid, otherOwner
    case noChecksum, noOwner, noSequence
    case identifierBytes, ownerBytes, checksumBytes, sequenceText
    var statement: String? {
        switch self {
        case .valid: nil
        case .otherOwner: "UPDATE business_migrations SET owner=42 WHERE sequence=1"
        case .noChecksum: "ALTER TABLE business_migrations DROP COLUMN checksum"
        case .noOwner: "ALTER TABLE business_migrations DROP COLUMN owner"
        case .noSequence: "ALTER TABLE business_migrations RENAME COLUMN sequence TO synthetic_sequence"
        // 0xFF never occurs in UTF-8, so no text conversion can accept it.
        case .identifierBytes: "UPDATE business_migrations SET identifier=x'FF' WHERE sequence=1"
        case .ownerBytes: "UPDATE business_migrations SET owner=x'FF' WHERE sequence=1"
        case .checksumBytes: "UPDATE business_migrations SET checksum=x'FF' WHERE sequence=1"
        // Text sorts after integers, so the two earlier rows stay in order.
        case .sequenceText: "UPDATE business_migrations SET sequence='synthetic' WHERE sequence=3"
        }
    }
    func library() async throws -> C5RetentionFixture {
        let fixture = try await c7UpgradedLibrary()
        if let statement { try await c7EditIntact(fixture, statement) }
        return fixture
    }
}
#endif
