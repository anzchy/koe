#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeDownload
import KoeStore

// What each boundary must leave behind. Written out here, not derived from the
// journal, the database or a projection of either.
private struct C4StageExpectation {
    let checkpoints: Int // how many leading entries of the full second-item history exist
    let reopenState: String
    let factState: String?
    let registrations: Int
    let sent: Bool
}
private func c4StageExpectation(_ stage: C4ProcessStage) -> C4StageExpectation {
    switch stage {
    case .waiting: .init(checkpoints: 1, reopenState: "requiresRecheck", factState: nil, registrations: 1, sent: false)
    case .connecting: .init(checkpoints: 2, reopenState: "requiresRecheck", factState: nil, registrations: 1, sent: false)
    case .receiving: .init(checkpoints: 5, reopenState: "requiresRecheck", factState: "intended", registrations: 1, sent: true)
    case .validating: .init(checkpoints: 7, reopenState: "requiresRecheck", factState: "intended", registrations: 1, sent: true)
    case .publishing: .init(checkpoints: 8, reopenState: "requiresRecheck", factState: "receiptDurable", registrations: 1, sent: true)
    case .commitUnknown: .init(checkpoints: 9, reopenState: "commitOutcomeUnknown", factState: "receiptDurable", registrations: 1, sent: true)
    case .commitReturnLost: .init(checkpoints: 9, reopenState: "registered", factState: "registered", registrations: 2, sent: true)
    case .registered: .init(checkpoints: 10, reopenState: "registered", factState: "registered", registrations: 2, sent: true)
    }
}
private func c4Lines(_ values: [(String, Int)], target: Int) -> [C4ProcessHistory.Checkpoint] {
    values.enumerated().map { index, value in
        .init(sequence: UInt64(index + 1), phase: value.0, effectiveBytes: UInt64(value.1), targetBytes: UInt64(target), hasIssue: false)
    }
}

// Serialized: a child process stops inside the first test it enters.
@Suite(.serialized, .storeExecutor) struct C4ProcessRecoveryTests {
    private func read(_ fixture: C4ProcessFixture) async throws -> C4ProcessReply {
        let result = try await C4ProcessChild.run(fixture.request(.history), in: fixture)
        guard result.status == C4ProcessChild.replied, let reply = result.reply, reply.issue == nil else { throw C4ProcessSetup.childFailed(result.status) }
        return reply
    }

    // Control: the child goes through the real public entry. It sees this
    // process's writer lease, then exactly the values this process stored.
    @Test func historyChildUsesTheRealPublicEntryInAnotherProcess() async throws {
        await C4ProcessChild.performIfRequested()
        let fixture = try C4ProcessFixture(), choices = try await C4ProcessListing.make().choices
        let library = try await KoeLibrary.open(.createNew(fixture.root)), store = TaskJournalStore(library: library)
        var seeds: [TaskJournalItemSeed] = []
        for (index, choice) in choices.enumerated() { seeds.append(try TaskJournalItemSeed(id: fixture.itemIDs[index], selection: choice)) }
        try await store.prepare()
        try await store.createBatch(fixture.batchID, items: seeds)
        let attempt = AttemptID(), epoch = UUID()
        _ = try await store.startAttempt(in: fixture.batchID, item: seeds[1], attemptID: attempt, runtimeItemID: UUID(),
                                         processEpoch: epoch, mode: .ordinary, replacing: nil)

        let busy = try await C4ProcessChild.run(fixture.request(.history), in: fixture)
        #expect(busy.status == C4ProcessChild.refused)
        #expect(busy.reply?.issue == .writerBusy)
        await library.close()

        let before = try c4Files(fixture.root)
        let reply = try await read(fixture), history = try #require(reply.history)
        #expect(reply.processID != getpid())
        #expect(history.batchID == fixture.batchID.rawValue && history.libraryID == fixture.root.libraryID.rawValue)
        #expect(history.items.map(\.id) == fixture.itemIDs.map(\.rawValue))
        #expect(history.items.map(\.attempts.count) == [0, 1, 0])
        #expect(history.items[1].currentAttemptID == attempt.rawValue)
        #expect(history.items[1].attempts.first?.processEpoch == epoch)
        #expect(history.items[1].attempts.first?.checkpoints.map(\.phase) == ["waiting"])

        let unknown = try await C4ProcessChild.run(fixture.request(.history, batch: BatchID()), in: fixture)
        #expect(unknown.status == C4ProcessChild.replied)
        #expect(unknown.reply != nil && unknown.reply?.issue == nil && unknown.reply?.history == nil)
        let after = try c4Files(fixture.root)
        #expect(after == before)
    }

    @Test func childRefusesADirectoryWithoutTheFixtureMarker() async throws {
        await C4ProcessChild.performIfRequested()
        let fixture = try C4ProcessFixture(marker: "not-the-fixture-marker")
        let result = try await C4ProcessChild.run(fixture.request(.produce, stage: .waiting), in: fixture)
        #expect(result.status == C4ProcessChild.badRequest)
        #expect(result.reply == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.location.path))
    }

    @Test(arguments: C4ProcessStage.allCases)
    func killedStageIsReadBackByNewProcessesWithoutChangingAnything(stage: C4ProcessStage) async throws {
        await C4ProcessChild.performIfRequested()
        let fixture = try C4ProcessFixture(), expected = c4StageExpectation(stage), partial = c4ProcessPartialBytes
        let payloads = try (0..<3).map { try c4ProcessPayload($0) }, total = payloads[1].count, small = payloads[0].count
        try #require(total > partial)
        let witness = try await C4ProcessChild.produceAndKill(fixture, at: stage)

        // Independent controls, before any recovery read: the stage is the last
        // committed row, and the files and sent requests match it.
        let full = c4Lines([("waiting", 0), ("connecting", 0), ("connecting", 0), ("receiving", 0), ("receiving", partial),
                            ("awaitingWindowEnd", total), ("validating", total), ("publishing", total),
                            ("commitUnknown", total), ("settled", total)], target: total)
        let lines = Array(full.prefix(expected.checkpoints)), last = try #require(lines.last)
        let key = fixture.itemIDs[1].rawValue.uuidString.lowercased()
        let stored = try await C4ProcessChild.oracle(fixture.root, """
            SELECT c.sequence,c.phase,c.effective_bytes FROM c4_task_items i JOIN c4_task_checkpoints c ON c.attempt_id=i.current_attempt_id
            WHERE i.item_id='\(key)' ORDER BY c.sequence DESC LIMIT 1
            """)
        try #require(stored == ["\(last.sequence)|\(last.phase)|\(last.effectiveBytes)"])
        let facts = try await C4ProcessChild.oracle(fixture.root, """
            SELECT h.state FROM c4_task_items i JOIN download_registration_handoffs h ON h.attempt_id=i.current_attempt_id WHERE i.item_id='\(key)'
            """)
        try #require(facts == (expected.factState.map { [$0] } ?? []))
        try #require(try await C4ProcessChild.oracle(fixture.root, "SELECT count(*) FROM registration_operations") == ["\(expected.registrations)"])
        let traffic = ["verify " + c4ProcessNames[0], "begin " + c4ProcessNames[0]]
            + (expected.sent ? ["verify " + c4ProcessNames[1], "begin " + c4ProcessNames[1]] : [])
        try #require(try fixture.traffic() == traffic)

        let audio = try fixture.audio()
        let saved = audio.filter { $0.value.bytes == payloads[0] }, rest = audio.filter { $0.value.bytes != payloads[0] }
        #expect(saved.count == 1 && saved.first?.value.links == 1)
        let parts = rest.filter { $0.key.hasPrefix("audio/.partial-") }, copies = rest.filter { $0.key.hasPrefix("audio/recording-") }
        #expect(parts.count + copies.count == rest.count)
        switch stage {
        case .waiting, .connecting:
            #expect(rest.isEmpty)
        case .receiving:
            #expect(parts.count == 1 && copies.isEmpty)
            #expect(parts.first?.value.bytes == payloads[1].prefix(partial))
        case .validating, .publishing:
            #expect(parts.count == 1 && copies.isEmpty)
            #expect(parts.first?.value.bytes == payloads[1] && parts.first?.value.links == 1)
        case .commitUnknown, .commitReturnLost:
            // A complete copy already exists. "Unknown" must not mean "no copy".
            #expect(parts.count == 1 && copies.count == 1)
            #expect(rest.values.allSatisfy { $0.bytes == payloads[1] && $0.links == 2 })
            #expect(Set(rest.values.map(\.inode)).count == 1)
        case .registered:
            #expect(parts.isEmpty && copies.count == 1)
            #expect(copies.first?.value.bytes == payloads[1] && copies.first?.value.links == 1)
        }

        // Two further new processes, each through the public open and history.
        let before = try c4Files(fixture.root)
        let one = try await read(fixture), two = try await read(fixture)
        let after = try c4Files(fixture.root)
        #expect(after == before)
        #expect(try fixture.traffic() == traffic) // reopening asked the source for nothing
        #expect(Set([getpid(), witness.processID, one.processID, two.processID]).count == 4)
        let history = try #require(one.history)
        #expect(two.history == history)

        #expect(history.batchID == fixture.batchID.rawValue && history.libraryID == fixture.root.libraryID.rawValue)
        try #require(history.items.count == 3)
        #expect(history.items.map(\.id) == fixture.itemIDs.map(\.rawValue))
        #expect(history.items.map(\.position) == [0, 1, 2])
        #expect(history.items.map(\.originalName) == c4ProcessNames)
        #expect(history.items.map(\.byteCount) == payloads.map { UInt64($0.count) })
        #expect(history.items.allSatisfy { $0.verifiedSerial == "SYNTHETIC-C4-PROCESS" })

        // The earlier finished download keeps its complete history and file.
        let old = try #require(history.items[0].attempts.first), oldEmissions = witness.emissions.filter { $0.itemID == witness.runtimeItems[0] }
        #expect(history.items[0].attempts.count == 1 && history.items[0].currentAttemptID == old.id)
        #expect(old.checkpoints == c4Lines([("waiting", 0), ("connecting", 0), ("connecting", 0), ("receiving", 0),
            ("awaitingWindowEnd", small), ("validating", small), ("publishing", small), ("commitUnknown", small), ("settled", small)], target: small))
        #expect(old.reopenState == "registered" && old.factRecovered == false)
        #expect(old.recordingID != nil && old.recordingID == old.factRecordingID)
        #expect(old.factCopyPath == saved.first?.key)
        matchesLiveQueue(old, oldEmissions)

        // The interrupted download: same attempt, bytes and order as the killed
        // Queue emitted, plus the current C2 fact.
        let attempt = try #require(history.items[1].attempts.first)
        let emissions = witness.emissions.filter { $0.itemID == witness.runtimeItems[1] }
        #expect(history.items[1].attempts.count == 1 && history.items[1].currentAttemptID == attempt.id)
        #expect(attempt.checkpoints == lines)
        #expect(attempt.reopenState == expected.reopenState)
        #expect(attempt.factState == expected.factState)
        #expect(attempt.factOperationID == attempt.operationID)
        #expect(attempt.factRecovered == (expected.factState == nil ? nil : false)) // not reconciled by reading
        #expect(attempt.factCopyPath == (expected.registrations == 2 ? copies.first?.key : nil))
        #expect((attempt.recordingID != nil) == (stage == .registered))
        if stage == .waiting {
            // The actual adapter confirmed waiting and held before connecting.
            #expect(witness.waitingAdapterBoundary)
            #expect(emissions.map(\.phase) == ["connecting"])
            #expect(attempt.id == emissions.first?.attemptID && attempt.processEpoch == emissions.first?.processEpoch)
        } else { matchesLiveQueue(attempt, emissions) }

        // The approved third item never started, and reopening did not start it.
        #expect(history.items[2].attempts.isEmpty && history.items[2].currentAttemptID == nil)
        #expect(!witness.emissions.contains { $0.itemID == witness.runtimeItems[2] })
    }
    private func matchesLiveQueue(_ attempt: C4ProcessHistory.Attempt, _ emissions: [C4ProcessEmission]) {
        #expect(!emissions.isEmpty)
        #expect(emissions.allSatisfy { $0.attemptID == attempt.id && $0.processEpoch == attempt.processEpoch })
        #expect(attempt.ordinal == 1 && attempt.historicalMode == "ordinary")
        #expect(attempt.operationID == emissions.last?.operationID)
        // Persistent sequence 1 is waiting; Queue sequence n is stored as n + 1.
        #expect(attempt.checkpoints.dropFirst().map { [$0.sequence, $0.effectiveBytes, $0.targetBytes] }
            == emissions.map { [$0.sequence + 1, $0.effectiveBytes, $0.targetBytes] })
        #expect(attempt.checkpoints.dropFirst().map(\.phase) == emissions.map(\.phase))
    }

    // Stored history is not a live binding: a new process that knows every old
    // identifier still cannot continue the old attempt.
    @Test func newProcessCannotContinueTheOldAttemptFromItsHistory() async throws {
        await C4ProcessChild.performIfRequested()
        let fixture = try C4ProcessFixture()
        let witness = try await C4ProcessChild.produceAndKill(fixture, at: .receiving), last = try #require(witness.emissions.last)
        try #require(last.itemID == witness.runtimeItems[1] && last.phase == "receiving")
        let before = try c4Files(fixture.root), traffic = try fixture.traffic(), history = try await read(fixture).history
        try #require(history != nil)
        let result = try await C4ProcessChild.run(fixture.request(.replay, replay: last), in: fixture)
        #expect(result.status == C4ProcessChild.refused)
        #expect(result.reply?.issue == .operationConflict)
        #expect(try await read(fixture).history == history)
        let after = try c4Files(fixture.root)
        #expect(after == before)
        #expect(try fixture.traffic() == traffic)
    }
}
#endif
