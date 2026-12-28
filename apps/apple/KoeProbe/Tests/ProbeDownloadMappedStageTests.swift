import Foundation
import Testing
import KoeSession
import KoeDownload
@testable import KoeProbeCore

private func mappedStageSnapshot() throws -> (ProbeBatchSnapshot, [UUID]) {
    var ledger = DownloadBatchLedger()
    let session = probeBatchSession()
    let items = try [1,2].map { try ledger.append(.init(session: session, entry: probeBatchEntry($0), candidate: .none)) }
    for item in items { try ledger.update(item, state: .saved, received: 73) }
    return (ProbeBatchSnapshot(state: .completed, progress: ledger.snapshot, currentItemID: items[0], reports: [], beganAt: .seconds(10), endedAt: .seconds(20)), items)
}
@Suite struct ProbeDownloadMappedStageTests {
    @Test func twoItemsOutOfOrderAndRepeatedAttemptsUseOnlyTheExplicitMap() throws {
        let (snapshot, items) = try mappedStageSnapshot()
        let first = UUID(), retry = UUID(), second = UUID()
        let shared = ProbeTimingInterval(scope: .batch, phase: .reconnect, began: .seconds(10), ended: .seconds(20), succeeded: true)
        let report = ProbeTimingReport(intervals: [shared, shared,
            .init(scope: .attempt(second), phase: .connection, began: .seconds(15), ended: .seconds(16), succeeded: true),
            .init(scope: .attempt(retry), phase: .connection, began: .seconds(13), ended: .seconds(14), succeeded: true),
            .init(scope: .attempt(first), phase: .connection, began: .seconds(11), ended: .seconds(12), succeeded: false)
        ], transfers: [], snapshot: snapshot, attemptItems: [first: items[0], retry: items[0], second: items[1]])
        let view = ProbeTimingPresentation(report: report)
        #expect(view.stageLines.count == 4)
        #expect(view.stageLines[1].hasPrefix("条目 2 · 传输尝试"))
        #expect(view.stageLines[2].hasPrefix("条目 1 · 传输尝试"))
        #expect(view.stageLines[3].hasPrefix("条目 1 · 传输尝试"))
        #expect(view.stageLines.filter { $0.contains("整批／共享") }.count == 1)
        #expect(view.stageLines[0].contains("不能相加"))
        #expect(view.sections[1].countLine == "建连次数：2 次；建连失败次数：1 次")
        #expect(view.sections[2].countLine == "建连次数：1 次；建连失败次数：0 次")
        for id in [first,retry,second] + items { #expect(!view.lines.joined().contains(id.uuidString)) }
    }
    @Test func missingOrUnknownMappingCannotUseTransferIDArrayPositionOrCurrentItem() throws {
        let (snapshot, items) = try mappedStageSnapshot()
        let missing = UUID(), unknown = UUID(), ghost = UUID()
        let report = ProbeTimingReport(intervals: [
            .init(scope: .attempt(missing), phase: .connection, began: .seconds(11), ended: .seconds(12), succeeded: false),
            .init(scope: .attempt(unknown), phase: .authentication, began: .seconds(12), ended: .seconds(13), succeeded: true)
        ], transfers: [
            .init(id: missing, itemID: items[1], requestedAt: .seconds(11), firstEffectiveByteAt: .seconds(12), lastEffectiveByteAt: .seconds(13), savedAt: .seconds(14), endedAt: .seconds(15), effectiveBytes: 73, requestBoundary: .commandSubmission)
        ], snapshot: snapshot, attemptItems: [unknown: ghost])
        let view = ProbeTimingPresentation(report: report)
        #expect(view.stageLines.count == 2)
        #expect(view.stageLines.allSatisfy { $0.hasPrefix("传输尝试（条目归属未提供）") })
        #expect(view.notes.contains { $0.contains("缺少映射或序号") })
        for id in [missing,unknown,ghost] + items { #expect(!view.lines.joined().contains(id.uuidString)) }
    }
    @Test func preparationIsLabelledSeparatelyAndNeverAddedToTheBatchDenominator() throws {
        let (snapshot, _) = try mappedStageSnapshot()
        let preparation = ProbeTimingInterval(scope: .batch, phase: .discovery, began: .zero, ended: .seconds(3), succeeded: true)
        let report = ProbeTimingReport(intervals: [preparation, preparation,
            .init(scope: .batch, phase: .authorizationWait, began: .seconds(3), ended: .seconds(5), succeeded: true),
            .init(scope: .batch, phase: .batchEndToEnd, began: .seconds(10), ended: .seconds(20), succeeded: true),
            .init(scope: .batch, phase: .listRead, began: .seconds(12), ended: .seconds(18), succeeded: true),
            .init(scope: .batch, phase: .connection, began: .seconds(13), ended: .seconds(14), succeeded: true),
            .init(scope: .batch, phase: .queued, began: .seconds(8), ended: .seconds(12), succeeded: true)
        ], transfers: [], snapshot: snapshot)
        let view = ProbeTimingPresentation(report: report)
        #expect(view.stageLines.count == 6)
        #expect(view.stageLines[0].contains("批前准备") && view.stageLines[1].contains("批前准备"))
        #expect(view.stageLines[2].contains("批内墙钟"))
        #expect(view.stageLines[3].contains("批内") && view.stageLines[3].contains("不能相加"))
        #expect(view.stageLines[5].contains("跨墙钟边界"))
        #expect(view.notes.contains { $0.contains("10.000 s") && $0.contains("20.000 s") })
        #expect(view.notes.contains { $0.contains("前置准备不加入") })
        #expect(view.sections[0].rateLines[2] == "端到端：14.60 B/s") // 146 / 10, not 146 / (10 + preparation).
        let missingWall = ProbeTimingPresentation(report: .init(intervals: [preparation], transfers: []))
        #expect(missingWall.notes.contains { $0.contains("墙钟边界未测") })
        #expect(missingWall.stageLines[0].contains("时段归属未测"))
    }
}
