import Foundation
import Testing
import KoeDownload

@Suite struct DownloadBatchTests {
    @Test func weightedProgressAndCancellationExcludeBothNumeratorAndDenominator() throws {
        var ledger = DownloadBatchLedger()
        let a = try ledger.append(downloadRequest(size: 1_048_576))
        _ = try ledger.append(downloadRequest(size: 9_437_184))
        try ledger.update(a, state: .saved, received: 1_048_576)
        #expect(ledger.snapshot.completedCount == 1)
        #expect(ledger.snapshot.fraction == 0.1)
        var example = DownloadBatchLedger()
        let first = try example.append(downloadRequest(size: 40_000_000))
        let cancel = try example.append(downloadRequest(size: 30_000_000))
        _ = try example.append(downloadRequest(size: 30_000_000))
        try example.update(first, state: .saved, received: 40_000_000)
        try example.cancel(cancel)
        #expect(example.snapshot.receivedBytes == 40_000_000)
        #expect(example.snapshot.targetBytes == 70_000_000)
        #expect(example.snapshot.cancelledCount == 1)
    }
    @Test func retryResolvesFailureButSkipRetainsHistoryAndPartialCompletion() throws {
        var ledger = DownloadBatchLedger()
        let first = try ledger.append(downloadRequest())
        let second = try ledger.append(downloadRequest())
        try ledger.update(first, state: .saved, received: 73)
        try ledger.update(second, state: .failed, received: 40)
        try ledger.retry(second)
        #expect(ledger.snapshot.receivedBytes == 73)
        try ledger.update(second, state: .saved, received: 73)
        #expect(ledger.snapshot.failureHistory == 1)
        #expect(ledger.snapshot.state == .completed)
        var skipped = DownloadBatchLedger()
        let id = try skipped.append(downloadRequest())
        try skipped.update(id, state: .failed, received: 40)
        try skipped.skip(id)
        #expect(skipped.snapshot.fraction == nil)
        #expect(skipped.snapshot.state == .partial)
        #expect(skipped.snapshot.failureHistory == 1)
        #expect(skipped.snapshot.skippedCount == 1)
    }
}
