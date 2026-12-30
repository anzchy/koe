import Foundation
import Testing
import KoeDownload

private actor C4ContractRecorder: DownloadLifecycleJournal {
    private var values: [DownloadLifecycleCheckpoint] = []
    func record(_ checkpoint: DownloadLifecycleCheckpoint) async throws { values.append(checkpoint) }
    func snapshot() -> [DownloadLifecycleCheckpoint] { values }
}

// These are contract compilation/value controls, not persistence/queue GREEN.
@Suite struct DownloadLifecycleContractTests {
    @Test func checkpointBindsActualAttemptAndBoundedEffectiveBytes() throws {
        let item = UUID(), attempt = UUID(), epoch = UUID()
        let value = try DownloadLifecycleCheckpoint(itemID: item, attemptID: attempt,
            processEpoch: epoch, sequence: 1, phase: .connecting, effectiveBytes: 0, targetBytes: 73)
        #expect(value.itemID == item && value.attemptID == attempt && value.processEpoch == epoch)
        #expect(value.sequence == 1 && value.effectiveBytes == 0 && value.targetBytes == 73)
        #expect(value.operationID == nil && value.registration == nil && value.issue == nil)
    }

    @Test func invalidSequenceOrByteBoundsUseClosedIssue() {
        let cases: [(UInt64, UInt64, UInt64)] = [
            (0, 0, 73), (UInt64.max, 0, 73), (1, 0, 0),
            (1, 74, 73), (1, 0, 128 * 1024 * 1024 + 1)
        ]
        for (sequence, received, target) in cases {
            do {
                _ = try DownloadLifecycleCheckpoint(itemID: UUID(), attemptID: UUID(), processEpoch: UUID(),
                    sequence: sequence, phase: .receiving, effectiveBytes: received, targetBytes: target)
                Issue.record("Invalid checkpoint was accepted")
            } catch { #expect(error as? DownloadLifecycleIssue == .invalidCheckpoint) }
        }
    }

    @Test func aC2ObservationCannotBeReboundToAnotherAttemptOrOperation() {
        let attempt = UUID(), operation = UUID()
        let observed = ManagedRegistrationAcknowledgement(operationID: operation, attemptID: attempt,
            state: .registered, recordingID: UUID(), copyID: UUID())
        for otherAttempt in [false, true] {
            do {
                _ = try DownloadLifecycleCheckpoint(itemID: UUID(), attemptID: otherAttempt ? UUID() : attempt,
                    processEpoch: UUID(), sequence: 1, phase: .settled, effectiveBytes: 73, targetBytes: 73,
                    operationID: otherAttempt ? operation : UUID(), registration: observed)
                Issue.record("C2 observation identity was changed")
            } catch { #expect(error as? DownloadLifecycleIssue == .inconsistentRegistration) }
        }
    }

    @Test func cancellationObservationDoesNotRewriteAnExistingC2Fact() throws {
        let attempt = UUID(), operation = UUID()
        let observed = ManagedRegistrationAcknowledgement(operationID: operation, attemptID: attempt,
            state: .registered, recordingID: UUID(), copyID: UUID())
        let value = try DownloadLifecycleCheckpoint(itemID: UUID(), attemptID: attempt,
            processEpoch: UUID(), sequence: 2, phase: .cancelRequested, effectiveBytes: 73, targetBytes: 73,
            registration: observed, issue: .cancelled)
        #expect(value.operationID == operation && value.registration == observed)
        #expect(value.phase == .cancelRequested && value.issue == .cancelled)
        #expect(value.registration?.permitsContinuation == true)
    }

    @Test func valueCrossesSendableJournalWithoutRestoringClockOrRequest() async throws {
        let recorder = C4ContractRecorder()
        let journal: any DownloadLifecycleJournal = recorder
        let value = try DownloadLifecycleCheckpoint(itemID: UUID(), attemptID: UUID(),
            processEpoch: UUID(), sequence: 1, phase: .waiting, effectiveBytes: 0, targetBytes: 73)
        try await journal.record(value)
        #expect(await recorder.snapshot() == [value])
        // This receiver is intentionally in-memory. It proves protocol/DTO
        // compilation only, not a durable Store acknowledgement or queue barrier.
    }
}
