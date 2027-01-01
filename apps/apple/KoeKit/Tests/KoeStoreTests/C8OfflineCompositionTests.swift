#if os(macOS)
import Foundation
import Darwin
import Testing
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore

// Selected alone in a child process; see C8Child.run.
@Suite(.storeExecutor) struct C8ChildEntryTests {
    @Test func childProcessEntry() async {
        await C8Child.performIfRequested()
        // Only the parent gets here. An accepted child has already exited.
        #expect(ProcessInfo.processInfo.environment["KOE_C8_CHILD_REQUEST"] == nil)
    }
}

@Suite(.storeExecutor) struct C8OfflineCompositionTests {
    // Shortest dangerous sequence: one saved and renamed, one half received,
    // the process killed, then retry, forced repeat, file loss and repair.
    // Expected at every step: same recording ID, same user title, no lost file.
    @Test func killedDownloadIsReopenedRetriedDeduplicatedAndRepairedUnderTheSameTitle() async throws {
        let box = try C8Sandbox()
        defer { withExtendedLifetime(box) {} }
        let firstBytes = try c4ProcessPayload(0), secondBytes = try c4ProcessPayload(1)
        let created = try await C8CLI.run("create", box)
        try #require(created.status == 0 && created.stdout == Data("LIBRARY open=confirmed\n".utf8))

        let killed = try await C8Child.run(.init(action: .interrupted, root: box.root, batchID: box.batchID, itemIDs: box.itemIDs),
                                           in: box, killWhenReady: true)
        try #require(killed.reason == .uncaughtSignal && killed.status == SIGKILL && killed.pid != getpid())
        let sent = ["verify " + c8Names[0], "begin " + c8Names[0], "verify " + c8Names[1], "begin " + c8Names[1]]
        #expect(try box.traffic() == sent)

        // Reopen: the saved recording is found, the interrupted one is known, nothing is requested.
        let library = try await KoeLibrary.open(.openExisting(box.root)), store = TaskJournalStore(library: library)
        let listed = try await library.recordings()
        try #require(listed.count == 1)
        let id = listed[0].id
        #expect(listed[0].title == c8Title && listed[0].originalName == c8Names[0] && listed[0].fileState == .present)
        let original = try #require(try await library.recording(id)).registration
        #expect(try Data(contentsOf: box.file(original.copy)) == firstBytes)
        let before = try #require(try await store.history(for: box.batchID))
        let stopped = try #require(before.items[1].attempts.last)
        #expect(before.items[0].attempts.last?.reopenState == .registered)
        #expect(stopped.reopenState == .requiresRecheck)
        #expect(stopped.checkpoints.contains { $0.effectiveBytes == UInt64(c4ProcessPartialBytes) })
        _ = try await DownloadRegistrationHandoff(library: library).reconcile()
        #expect(try box.traffic() == sent)

        // Candidate choice: the saved copy is recognised; the interrupted item needs an explicit retry.
        let card = try await C8Card.make(inventory: LibraryCandidateInventory(library: library))
        let known = try await card.select(0)
        #expect(c8CandidateState(known) == .verified && !known.downloadRequired)
        await #expect(throws: ListingFailure.inventoryFailure) { _ = try await card.select(1) }

        // Manual retry of the interrupted recording, from zero.
        let retryCard = try await C8Card.make(inventory: LibraryCandidateInventory(library: library,
            retrying: TaskJournalRetryScope(batchID: box.batchID, itemID: box.itemIDs[1], replacing: stopped.id)))
        let retried = try await c8Download(library, card: retryCard, selection: try await retryCard.select(1), log: box.log,
                                           batch: box.batchID, item: box.itemIDs[1], replacing: stopped.id)
        #expect(try c8SavedBytes(retried) == secondBytes)
        let after = try #require(try await store.history(for: box.batchID))
        #expect(after.items[1].attempts.count == 2 && after.items[1].attempts.first?.id == stopped.id)
        #expect(after.items[1].attempts.last?.reopenState == .registered)
        #expect(after.items[1].attempts.last?.checkpoints.first?.effectiveBytes == 0)
        #expect(after.items[2].attempts.isEmpty)

        // Forced repeat of the first recording: same content, so still one recording and one file.
        let forceCard = try await C8Card.make(inventory: LibraryCandidateInventory(library: library))
        let forced = try await forceCard.select(0, force: true)
        #expect(forced.downloadRequired)
        let repeated = try await c8Download(library, card: forceCard, selection: forced, log: box.log)
        #expect(repeated.registration?.recordingID == id.rawValue)
        #expect(try await library.recordings().count == 2)
        #expect(try box.formalFiles() == 2)
        let deduplicated = try #require(try await library.recording(id)).registration
        #expect(deduplicated.copy == original.copy && deduplicated.title == c8Title)
        await library.close()

        // The file disappears while the library is closed.
        let kept = box.location.appendingPathComponent("kept-original.ogg")
        try FileManager.default.moveItem(at: box.file(original.copy), to: kept)
        let reopened = try await KoeLibrary.open(.openExisting(box.root))
        let lost = try await reopened.recordings().first { $0.id == id }
        #expect(lost?.fileState == .missing && lost?.title == c8Title)
        let repairCard = try await C8Card.make(inventory: LibraryCandidateInventory(library: reopened))
        let missing = try await repairCard.select(0)
        #expect(c8CandidateState(missing) == .missing && missing.downloadRequired)
        let repaired = try await c8Download(reopened, card: repairCard, selection: missing, log: box.log)
        #expect(repaired.registration?.recordingID == id.rawValue)
        #expect(try c8SavedBytes(repaired) == firstBytes)
        let replacement = try #require(try await reopened.recording(id)).registration
        #expect(replacement.copy.id != original.copy.id && replacement.title == c8Title)
        let finalCard = try await C8Card.make(inventory: LibraryCandidateInventory(library: reopened))
        let settled = try await finalCard.select(0)
        #expect(c8CandidateState(settled) == .verified && !settled.downloadRequired)
        let present = try await reopened.recordings()
        #expect(present.count == 2 && present.allSatisfy { $0.fileState == .present })
        await reopened.close()

        // Other processes agree: the command line program and the system's own SQLite.
        let inspected = try await C8CLI.run("inspect", box)
        #expect(inspected.status == 0 && inspected.stdout == Data("LIBRARY open=confirmed\n".utf8))
        for recording in present {
            let found = try await C8CLI.run("lookup", box, recording: recording.id)
            #expect(found.status == 0 && found.stdout == Data("LIBRARY record=found\n".utf8))
        }
        let stored = try await c7SQLite(LibraryLayout(root: box.root).databaseLocation,
            "SELECT count(*)||'|'||count(title)||'|'||max(title) FROM logical_recordings")
        #expect(stored == "2|1|" + c8Title)
        #expect(try Data(contentsOf: kept) == firstBytes) // the moved file was never touched
        #expect(try box.traffic() == sent + ["verify " + c8Names[1], "begin " + c8Names[1],
                                             "verify " + c8Names[0], "begin " + c8Names[0],
                                             "verify " + c8Names[0], "begin " + c8Names[0]])
    }

    // Shortest dangerous sequence: the copy is saved, the card check fails or
    // gives no answer, and the next recording is about to be requested.
    @Test(arguments: C8Retention.allCases)
    func cardCheckFailureStopsTheQueueBeforeTheNextRequestAndSurvivesReopening(_ result: C8Retention) async throws {
        let box = try C8Sandbox()
        defer { withExtendedLifetime(box) {} }
        let child = try await C8Child.run(.init(action: .retention, root: box.root, batchID: box.batchID, itemIDs: box.itemIDs, retention: result), in: box)
        try #require(child.reason == .exit && child.status == 0 && child.pid != getpid())
        let reply = try JSONDecoder().decode(C8RetentionReply.self, from: Data(contentsOf: box.reply))
        #expect(reply.paused && reply.thirdWaiting && !reply.secondSaved)
        // The second recording was being checked, but its file was never requested.
        let sent = ["verify " + c8Names[0], "begin " + c8Names[0], "verify " + c8Names[1]]
        #expect(try box.traffic() == sent)

        let library = try await KoeLibrary.open(.openExisting(box.root)), store = TaskJournalStore(library: library)
        let listed = try await library.recordings()
        try #require(listed.count == 1)
        #expect(listed[0].title == c8Title && listed[0].fileState == .present)
        let registration = try #require(try await library.recording(listed[0].id)).registration
        #expect(try Data(contentsOf: box.file(registration.copy)) == c4ProcessPayload(0))
        #expect(try box.formalFiles() == 1)
        let retention = try #require(try await RetentionObservationStore(library: library).history(for: registration.attemptID))
        #expect(retention.record.recordingID == listed[0].id && retention.record.copyID == registration.copy.id)
        let expected: RetentionVisibleOutcome = result == .unknown ? .downloadSucceededCardUnconfirmed : .downloadSucceededCardAnomalous
        #expect(retention.assessment.outcome == expected)
        let unfinished = try await store.batches(unfinishedOnly: true)
        #expect(unfinished.map(\.id) == [box.batchID] && unfinished.first?.registeredCount == 1)
        let history = try #require(try await store.history(for: box.batchID))
        #expect(history.items[1].attempts.allSatisfy { $0.reopenState != .registered })
        #expect(history.items[2].attempts.isEmpty)
        let card = try await C8Card.make(inventory: LibraryCandidateInventory(library: library))
        let known = try await card.select(0)
        #expect(c8CandidateState(known) == .verified && !known.downloadRequired)
        await library.close()
        #expect(try await C8CLI.run("lookup", box, recording: listed[0].id).status == 0)
        #expect(try box.traffic() == sent) // reopening asked the card for nothing
    }

    // One recording on the card is above the file limit. It is refused, and the
    // others still pass the policy's own list checks, download and register.
    @Test func oversizedRecordingIsRefusedWhileTheOthersDownloadAndRegister() async throws {
        let box = try C8Sandbox()
        defer { withExtendedLifetime(box) {} }
        var entries = try C8Card.defaultEntries()
        let oversized = RecordingEntry(index: entries[1].index, originalName: entries[1].originalName,
                                       recordedTime: entries[1].recordedTime, byteCount: ReceiveLimits.maximumFileBytes + 1)
        entries[1] = oversized
        let library = try await KoeLibrary.open(.createNew(box.root))
        let card = try await C8Card.make(inventory: LibraryCandidateInventory(library: library), entries: entries)
        await #expect(throws: ListingFailure.exceedsFileLimit) { _ = try await card.select(1) }
        await #expect(throws: ListingFailure.exceedsFileLimit) { _ = try await card.select(1, force: true) }

        // The refusals did not end the view: both other recordings can be selected from it.
        let selections = [try await card.select(0), try await card.select(2)]
        #expect(selections.allSatisfy { $0.downloadRequired && $0.userSnapshot.entries.contains(oversized) })
        let journal = TaskJournalDownloadJournal(store: TaskJournalStore(library: library), batchID: box.batchID)
        let source = C8Source(card: card, baseline: selections[0].userSnapshot, log: box.log)
        let made = try await c8Queue(library, card: card, selections: selections, source: source,
                                     batch: box.batchID, mode: .ordinary, journal: journal)
        // Asked directly, the same queue refuses it too and keeps only the other two.
        await #expect(throws: DownloadIssue.invalidSize) {
            _ = try await made.queue.enqueue(DownloadRequest(session: selections[0].session, entry: oversized, candidate: .none))
        }
        #expect(await made.queue.snapshot().items.map(\.id) == made.queued.map(\.id))
        try await journal.approve([
            try TaskJournalQueueApproval(queued: made.queued[0], selection: selections[0], stableItemID: box.itemIDs[0]),
            try TaskJournalQueueApproval(queued: made.queued[1], selection: selections[1], stableItemID: box.itemIDs[2]),
        ])
        let first = await made.queue.events(for: made.queued[0].id), second = await made.queue.events(for: made.queued[1].id)
        try await made.queue.start()
        let firstReport = try await c4DurableFinished(first)
        // A failed first item pauses the queue, and the second would never finish.
        guard case .saved = firstReport.download else {
            await made.queue.shutdown(); await library.close()
            Issue.record("the first ordinary recording was not saved: \(firstReport.download)")
            return
        }
        let reports = [firstReport, try await c4DurableFinished(second)]
        await made.queue.shutdown()
        #expect(reports.allSatisfy { $0.registration?.permitsContinuation == true })
        #expect(try c8SavedBytes(reports[0]) == c4ProcessPayload(0))
        #expect(try c8SavedBytes(reports[1]) == c4ProcessPayload(2))
        let listed = try await library.recordings()
        #expect(listed.map(\.originalName).sorted() == [c8Names[0], c8Names[2]])
        #expect(try box.formalFiles() == 2)
        #expect(try box.traffic() == ["verify " + c8Names[0], "begin " + c8Names[0], "verify " + c8Names[2], "begin " + c8Names[2]])
        await library.close()
    }
}
#endif
