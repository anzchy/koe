#if os(macOS)
import Foundation
import Darwin
import GRDB
import Testing
@testable import KoeStore

private let c7Ready = Data("C7_CHILD_READY\n".utf8)

// The test process starts a second copy of itself for exactly one scenario.
// That child runs the real library code, reports the boundary it has reached
// and waits there until the parent kills it.
private enum C7Child {
    static let variable = "KOE_C7_KILL_CHILD"
    struct Request: Codable { let scenario: String; let root: ManagedLibraryRoot }
    static var request: Request? {
        ProcessInfo.processInfo.environment[variable].flatMap { try? JSONDecoder().decode(Request.self, from: Data($0.utf8)) }
    }
    static func holdHere() -> Never {
        FileHandle.standardOutput.write(c7Ready)
        _ = try? FileHandle.standardInput.readToEnd() // also ends if the parent disappears
        _exit(70)
    }
    static func killAtBoundary(_ scenario: String, root: ManagedLibraryRoot) throws {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--test-bundle-path"), arguments.indices.contains(flag + 1) else { throw C7Setup.helperMissing }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: arguments[0])
        child.arguments = ["--test-bundle-path", arguments[flag + 1], "--filter", "C7ProcessKillTests", arguments[flag + 1], "--testing-library", "swift-testing"]
        child.environment = ProcessInfo.processInfo.environment.merging(
            [variable: String(decoding: try JSONEncoder().encode(Request(scenario: scenario, root: root)), as: UTF8.self)]) { $1 }
        child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        try child.run()
        try output.fileHandleForWriting.close(); try input.fileHandleForReading.close()
        let pid = child.processIdentifier
        let deadline = DispatchWorkItem { Darwin.kill(pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
        var seen = Data(), reached = false
        while !reached {
            let bytes = output.fileHandleForReading.availableData
            if bytes.isEmpty { break }
            seen.append(bytes); reached = seen.range(of: c7Ready) != nil
        }
        deadline.cancel()
        if child.isRunning { Darwin.kill(pid, SIGKILL) }
        child.waitUntilExit()
        // An early exit or timeout is a setup failure, never crash coverage.
        guard reached, child.terminationReason == .uncaughtSignal, child.terminationStatus == SIGKILL else { throw C7Setup.childNotReady }
    }
}

@Suite(.serialized) struct C7ProcessKillTests {
    @Test(arguments: ["copied", "verified", "hotJournal", "committed"])
    func killedUpgradeKeepsTheOriginalFactsAndCanBeRepeated(scenario: String) async throws {
        if let request = C7Child.request {
            guard request.scenario == scenario else { return }
            let library = try await KoeLibrary.open(.openExisting(request.root))
            try await library.withValidatedDatabase { database in
                let large = c7Step { db in
                    // A tiny spill limit forces real page writes before commit.
                    try db.execute(sql: """
                        PRAGMA cache_size=2; PRAGMA cache_spill=2; CREATE TABLE synthetic_large(value);
                        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<300) INSERT INTO synthetic_large SELECT zeroblob(8192) FROM n;
                        """)
                    C7Child.holdHere()
                }
                try database.upgradeBusinessMigrations(LibraryDatabase.businessMigrations + (scenario == "hotJournal" ? [large] : [])) { step in
                    if (step == .backupCopied && scenario == "copied") || (step == .backupVerified && scenario == "verified")
                        || (step == .migrationCommitted && scenario == "committed") { C7Child.holdHere() }
                }
            }
            return
        }
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        let before = try Data(contentsOf: fixture.layout.databaseLocation)
        try C7Child.killAtBoundary(scenario, root: fixture.root)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.verifiedBackups.count == (scenario == "copied" ? 0 : 1))
        if scenario == "hotJournal" {
            // Proof that the kill landed inside a write that reached the file.
            let journal = try Data(contentsOf: fixture.state.appendingPathComponent("library.sqlite-journal"))
            #expect(!journal.isEmpty)
            #expect(try Data(contentsOf: fixture.layout.databaseLocation) != before)
            #expect(report.condition == .interruptedWrite && report.steps == [.reopenToFinishRollback])
        } else { #expect(report.condition == (scenario == "committed" ? .ready : .upgradeAvailable)) }
        let reopened = try await KoeLibrary.open(.openExisting(fixture.root))
        #expect(try await reopened.recording(fixture.registration.recordingID)?.registration == fixture.registration)
        await reopened.close()
        if scenario != "committed" { #expect(try Data(contentsOf: fixture.layout.databaseLocation) == before) }
        try await c7Upgrade(fixture)
        #expect(await LibraryRecovery.inspect(fixture.root).condition == .ready)
        #expect(await LibraryRecovery.inspect(fixture.root).verifiedBackups.count == 1)
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try await fixture.sql("PRAGMA integrity_check") == "ok")
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }

    @Test(arguments: ["preserved", "emptied", "replaced"])
    func killedRestoreCanBeRepeatedFromTheSameBackup(scenario: String) async throws {
        if let request = C7Child.request {
            guard request.scenario == scenario else { return }
            _ = try LibraryRecovery.restore(request.root, backup: 1) { step in
                if (step == .damagedCopyPreserved && scenario == "preserved") || (step == .destinationEmptied && scenario == "emptied")
                    || (step == .databaseReplaced && scenario == "replaced") { C7Child.holdHere() }
            }
            return
        }
        let fixture = try C5RetentionFixture()
        try await c7OldLibrary(fixture)
        try await c7Upgrade(fixture)
        try fixture.overwrite(0, Data(repeating: 0xA5, count: 4096))
        let damaged = try Data(contentsOf: fixture.layout.databaseLocation)
        try C7Child.killAtBoundary(scenario, root: fixture.root)
        let report = await LibraryRecovery.inspect(fixture.root)
        #expect(report.condition == (scenario == "replaced" ? .upgradeAvailable : .damaged))
        if scenario != "replaced" { _ = try await LibraryRecovery.restore(fixture.root, backup: 1) }
        #expect(try await fixture.facts() == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.state.appendingPathComponent("damaged/damaged-000001.sqlite")) == damaged)
        #expect(try await fixture.facts(at: fixture.backup(1)) == fixture.expectedFacts)
        #expect(try Data(contentsOf: fixture.audioFile) == fixture.bytes)
    }
}
#endif
