import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore
import Testing
@testable import KoeAppCore

@Suite struct DownloadTextTests {
    private let text = DownloadText()
    private let steps = DownloadStep.allCases.map(DownloadPhase.running)
    private var phases: [DownloadPhase] {
        let endings: [DownloadPhase] = [.finished(.completed), .finished(.partial), .finished(.cancelled)]
        return steps + [.stopping] + endings + DownloadProblem.all.map(DownloadPhase.paused)
    }

    @Test func everyStateIsNamedAndExplained() {
        for phase in phases {
            #expect(!text.title(phase).isEmpty && !text.note(phase, saved: 1, unregistered: 1, total: 3).isEmpty)
        }
        #expect(Set(steps.map(text.title)).count == steps.count)
        #expect(Set(DownloadProblem.all.map(\.title)).count == DownloadProblem.all.count)
        #expect(Set(DownloadAction.allCases.map(\.button)).count == DownloadAction.allCases.count)
        #expect(DownloadProblem.all.allSatisfy { !$0.actions.isEmpty && $0.actions.contains(.end) })
    }

    @Test func nothingIsClaimedThatIsNotKnown() {
        for problem in DownloadProblem.all {
            #expect(!problem.note.contains("可能已经发送") && !problem.title.contains("可能已经发送"))
            #expect(!problem.title.contains("已入库"))
            if problem.actions.contains(.retry) { #expect(problem.note.contains("从头下载")) }
        }
        for result in DownloadResult.allCases where result != .saved {
            #expect(!text.result(result).contains("已入库"))
        }
        #expect(text.note(.running(.checking), saved: 0, unregistered: 0, total: 1).contains("还没有开始传输"))
    }

    @Test(arguments: [DownloadEnding.partial, .cancelled])
    func completeFileIsNotCountedAsNotDownloaded(ending: DownloadEnding) {
        #expect(text.note(.finished(ending), saved: 1, unregistered: 1, total: 3)
            == "3 条中有 1 条已在录音库中，另有 1 条已保存、待登记，不用重新下载，其余没有入库。")
        #expect(text.note(.finished(ending), saved: 0, unregistered: 1, total: 1) == "1 条中有 0 条已在录音库中，另有 1 条已保存、待登记，不用重新下载。")
        #expect(text.note(.finished(ending), saved: 2, unregistered: 0, total: 2) == "2 条中有 2 条已在录音库中。")
    }

    // Neither sentence may say more than is known.
    @Test func missingContentIsNotCalledASentRequest() {
        #expect(!DownloadProblem.notAnswered.note.contains("请求"))
        #expect(DownloadProblem.cleanupUnfinished.note.contains("已入库") && !DownloadProblem.cleanupUnfinished.note.contains("清单"))
    }

    // The page offers neither button any more.
    @Test func endedBatchDoesNotAskForARetry() {
        for problem in [DownloadProblem.connectionLost, .libraryUnavailable, .libraryChanged, .listChanged, .differentCard, .checkFailed] {
            let note = text.note(.finished(.failed(problem)), saved: 0, unregistered: 0, total: 1)
            #expect(!note.contains("重试") && !note.contains("结束后"))
        }
    }

    @MainActor @Test func onlyALostConnectionIsCalledOne() {
        let unclear: [any Error] = [ListingFailure.busy, ListingFailure.incomplete, ListingFailure.transportFailure,
                                    ListingFailure.sessionChanged, CardDownloadFailure.busy, CancellationError()]
        for error in unclear {
            #expect(DownloadModel.problem(beforeStart: error, isConnected: true) == .checkFailed)
            #expect(DownloadModel.problem(beforeStart: error, isConnected: false) == .connectionLost)
        }
        // A known reason is named, whatever happened to the connection.
        for isConnected in [false, true] {
            #expect(DownloadModel.problem(beforeStart: StoreIssue.closed, isConnected: isConnected) == .libraryUnavailable)
            #expect(DownloadModel.problem(beforeStart: ListingFailure.selectionChanged, isConnected: isConnected) == .listChanged)
            #expect(DownloadModel.problem(beforeStart: SessionFailure.identityChanged, isConnected: isConnected) == .differentCard)
        }
    }

    // Internal words, a file path or an address would mean nothing to a reader.
    @Test func wordingIsPlainChinese() {
        let all = phases.flatMap { [text.title($0), text.note($0, saved: 1, unregistered: 1, total: 3)] }
        for line in all {
            #expect(line.range(of: "[A-Za-z]{2,}", options: .regularExpression).map { ["koe", "Mac", "Wi"].contains(String(line[$0])) } ?? true)
            #expect(!line.contains("/"))
        }
    }

    // The measurement of #8 is not complete, so nothing may promise a speed.
    @Test func wiFiIsNotPromisedToBeFaster() {
        for phase in phases {
            let words = text.title(phase) + text.note(phase, saved: 1, unregistered: 1, total: 3)
            #expect(!words.contains("倍") && !words.contains("更快"))
        }
    }

    // Nothing may have been saved, and the hotspot may still be open.
    @Test func checkOfAllOriginalsSaysOnlyWhatIsSo() {
        func note(saved: Int, mayBeOpen: Bool) -> String {
            text.note(.running(.confirmingAll), saved: saved, unregistered: 0, total: 2, mayHotspotBeOpen: mayBeOpen)
        }
        for mayBeOpen in [false, true] {
            #expect(!note(saved: 0, mayBeOpen: mayBeOpen).contains("已入库") && note(saved: 1, mayBeOpen: mayBeOpen).contains("已入库"))
            for saved in [0, 1] { #expect(note(saved: saved, mayBeOpen: mayBeOpen).contains("可能还开着") == mayBeOpen) }
        }
    }

    @Test func openHotspotIsClosedAgainOnlyIfThatIsPossible() {
        func note(_ canClose: Bool) -> String {
            text.note(.paused(.hotspotNotClosed), saved: 1, unregistered: 0, total: 1, canCloseHotspot: canClose)
        }
        #expect(note(true).contains("再请录音卡关闭") && !note(true).contains("无法关闭"))
        #expect(!note(false).contains("重新检查") && note(false).contains("无法关闭") && note(false).contains("请自己确认"))
        for canClose in [true, false] { #expect(note(canClose).contains("可能还开着")) }
    }

    // #115: what the note asks for first is what the main button does.
    @Test func mainButtonDoesWhatTheNoteAsksFor() {
        for canClose in [true, false] {
            let note = text.note(.paused(.hotspotNotClosed), saved: 1, unregistered: 0, total: 1, canCloseHotspot: canClose)
            #expect(note.contains(DownloadProblem.hotspotNotClosed.actions[0].button))
        }
        #expect(DownloadAction.checkCard.button == "核对卡上原件")
        for problem in DownloadProblem.all where problem.actions == [.end] && (problem.note.contains("请先") || problem.note.contains("全部录音")) {
            #expect(problem.note.contains("结束"), "\(problem)")
        }
        for problem in [DownloadProblem.connectionLost, .libraryUnavailable, .libraryChanged, .checkFailed] {
            #expect(text.dismissButton(.finished(.failed(problem))) == "返回录音卡")
        }
        for ending in [DownloadEnding.completed, .partial, .cancelled] { #expect(text.dismissButton(.finished(ending)) == "完成") }
        #expect(text.note(.finished(.failed(.libraryUnavailable)), saved: 0, unregistered: 0, total: 1).contains("返回后"))
        let occupied = LibraryProblem.downloadNotFinished
        #expect(occupied.action == .retry && occupied.advice.contains("重试") && occupied.advice.contains("退出 koe"))
    }

    @Test func onlyProblemsAreMarked() {
        for phase in phases {
            let isPaused = if case .paused = phase { true } else { false }
            #expect(phase.isProblem == isPaused)
        }
        #expect(DownloadPhase.finished(.failed(.checkFailed)).isProblem && !DownloadPhase.idle.isProblem)
    }

    @Test func expiredCheckIsNotAnInterruption() {
        #expect(!DownloadProblem.approvalExpired.title.contains("中断"))
        #expect(DownloadProblem.approvalExpired.note.contains("重新核对"))
    }

    @Test func originalBeforeTheLastCheckIsNotCalledPresent() {
        var item = DownloadItem(.synthetic("one"))
        item.result = .saved
        item.original = .pending
        #expect(text.status(item) == "已入库 · 卡上原件待核对")
    }

    @Test func bluetoothQuestionNamesEveryRecording() {
        let question = text.bluetoothQuestion(["录音甲", "录音乙"])
        #expect(question.contains("2 条") && question.contains("录音甲") && question.contains("录音乙"))
        #expect(question.contains("从头下载") && question.contains("不会重传"))
    }

    @Test func resultAndOriginalAreShownNextToEachOther() {
        var item = DownloadItem(.synthetic("one"))
        #expect(text.status(item) == "等待下载")
        item.result = .saved
        item.original = .unknown
        #expect(text.status(item) == "已入库 · 卡上状态待确认")
        #expect(text.spoken(item) == "1月1日 08:00 的录音，1.0 MB，已入库，卡上状态待确认")
    }

    @Test(arguments: [(nil, "剩余时间未知"), (4, "马上就好"), (31, "大约还要 40 秒"), (61, "大约还要 2 分钟")] as [(Int?, String)])
    func timeLeftIsRounded(seconds: Int?, expected: String) {
        #expect(text.timeLeft(seconds.map { Duration.seconds($0) }) == expected)
    }

    @Test func interruptionNamesBothKinds() {
        let open = InterruptedDownload(id: UUID(), title: "one", isSaved: false)
        let saved = InterruptedDownload(id: UUID(), title: "two", isSaved: true)
        #expect(text.interrupted([], recovered: 0, failed: false) == nil)
        let shown = text.interrupted([open, saved], recovered: 1, failed: false) ?? ""
        #expect(shown.contains("中断") && shown.contains("待登记") && shown.contains("已补登记 1 条"))
    }
}

@Suite struct RemainingTimeTests {
    private func estimate(_ samples: [(Double, UInt64)], target: UInt64 = 1_000_000, now: Double? = nil) -> Duration? {
        var time = RemainingTime()
        for (second, bytes) in samples { time.add(bytes, at: .seconds(second)) }
        return time.estimate(target: target, now: .seconds(now ?? samples.last?.0 ?? 0))
    }

    @Test func bothThresholdsAreNeeded() {
        #expect(estimate([]) == nil)
        #expect(estimate([(0, 10_000), (2.9, 200_000)]) == nil) // too short
        #expect(estimate([(0, 10_000), (4, 65_535)]) == nil) // too little
        #expect(estimate([(0, 10_000), (3, 100_000)]) == .seconds(30))
    }

    @Test func estimateEndsWithTheProgress() {
        let samples: [(Double, UInt64)] = [(0, 10_000), (3, 100_000)]
        #expect(estimate(samples, now: 6) != nil)
        #expect(estimate(samples, now: 6.1) == nil)
        // The same number again is not progress.
        #expect(estimate(samples + [(6, 100_000)], now: 6.1) == nil)
    }

    @Test func onlyTheRecentSpeedCounts() {
        // Fast at first, then 10 KB a second.
        let fast: [(Double, UInt64)] = [(0, 1_000), (1, 400_000)]
        let slow = (0...20).map { (second: Int) -> (Double, UInt64) in
            (Double(second) + 2, 400_000 + UInt64(second + 1) * 10_000)
        }
        #expect(estimate(fast + slow, target: 710_000) == .seconds(10))
    }

    @Test func finishedRecordingHasNoTimeLeft() {
        #expect(estimate([(0, 10_000), (4, 1_000_000)]) == nil)
    }

    @MainActor @Test func estimateDisappearsWhenNothingArrives() {
        let clock = TestClock()
        let progress = DownloadProgress(now: { clock.now })
        progress.begin(1_000_000)
        #expect(progress.received == 0 && progress.remaining == nil)
        progress.add(10_000)
        clock.advance(3)
        progress.add(100_000)
        #expect(progress.remaining == .seconds(30))
        clock.advance(4)
        progress.update()
        #expect(progress.remaining == nil && progress.received == 100_000)
        progress.begin(5)
        #expect(progress.received == 0 && progress.target == 5)
        progress.end()
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Duration.zero
    var now: Duration { lock.withLock { value } }
    func advance(_ seconds: Int) { lock.withLock { value += .seconds(seconds) } }
}

@MainActor @Suite struct DownloadDemoTests {
    private func downloads(_ name: String, page: String = "connect") throws -> DownloadModel {
        let folder = try TestFolder()
        let model = AppModel(arguments: ["koe", "--demo=" + page, "--download=" + name], place: folder.place)
        #expect(model.isDemo)
        return model.downloads
    }

    @Test func everyNameShowsItsState() throws {
        for name in DemoDownloads.names {
            let model = try downloads(name)
            let isNotice = name == "interrupted" || name == "recovered"
            #expect((model.phase == .idle) == isNotice, "\(name)")
            #expect(isNotice || model.items.count == 5, "\(name)")
        }
        #expect(try downloads("typo").phase == .idle)
        #expect(try downloads("interrupted").interrupted.count == 2)
        #expect(try downloads("recovered").recovered == 2)
    }

    @Test func everyProblemCanBeLookedAt() throws {
        var found: [String] = []
        for name in DemoDownloads.names {
            switch try downloads(name).phase {
            case .paused(let problem), .finished(.failed(let problem)): found.append(problem.title)
            default: break
            }
        }
        #expect(Set(found) == Set(DownloadProblem.all.map(\.title)))
    }

    @Test func timeIsShownOnlyWhereItIsKnown() throws {
        #expect(try downloads("receiving").progress.remaining != nil)
        #expect(try downloads("no-time").progress.remaining == nil)
        #expect(try downloads("no-time", page: "library").progress.received > 0)
    }

    @Test func bluetoothQuestionCanBeLookedAt() throws {
        let model = try downloads("use-bluetooth")
        #expect(model.isConfirmingBluetooth && model.remainingItems.count == 4)
        #expect(model.shownCount == "还剩 \(model.remainingItems.count) 条") // the page behind the question
        model.confirmBluetooth()
        #expect(model.phase == .running(.receiving) && !model.isConfirmingBluetooth)
    }

    @Test func bothNotesAboutAnOpenHotspotCanBeLookedAt() throws {
        let open = try downloads("hotspot-open"), gone = try downloads("hotspot-not-closable")
        #expect(open.phase == gone.phase && open.canCloseHotspot && !gone.canCloseHotspot)
    }

    @Test func everyStepCanBeLookedAt() throws {
        let shown = try DemoDownloads.names.map { try downloads($0).phase }
        #expect(DownloadStep.allCases.allSatisfy { shown.contains(.running($0)) })
    }

    // #115: these steps are about the whole batch.
    @Test(arguments: [("wifi-closing", 5), ("wifi-confirming", 5), ("hotspot-open", 2), ("stopping", 1)])
    func stepsForTheWholeBatchNameNoSingleRecording(name: String, saved: Int) throws {
        let model = try downloads(name)
        #expect(model.currentItem != nil && model.shownTitle == nil)
        #expect(model.shownCount == "已入库 \(saved) 条，共 5 条")
    }

    @Test func stepsForOneRecordingNameIt() throws {
        // The one that has just failed is still to be downloaded. A complete file is not.
        for (name, left) in [("receiving", 4), ("checking", 4), ("wifi-requesting", 4), ("failed", 4), ("use-bluetooth", 4),
                             ("wifi-unpublished", 3), ("not-registered", 3), ("original-unknown", 3)] {
            let model = try downloads(name)
            #expect(model.shownTitle == model.currentItem?.title && model.shownTitle != nil)
            #expect(model.shownCount == "还剩 \(left) 条", "\(name)")
        }
        for name in ["preparing", "completed", "not-started"] {
            let model = try downloads(name)
            #expect(model.shownTitle == nil && model.shownCount == nil)
        }
    }

    // After a failure there is a current recording, but these are about all that are left.
    @Test(arguments: [DownloadPhase.running(.approving), .running(.switching), .paused(.wifiNotUsed), .paused(.approvalExpired)])
    func anotherSwitchNamesNoSingleRecording(phase: DownloadPhase) throws {
        let model = try downloads("hotspot-lost")
        #expect(model.shownTitle != nil)
        model.show(phase, items: model.items, current: model.current, isOverWiFi: true)
        #expect(model.currentItem?.result == .failed && model.shownTitle == nil)
        #expect(model.shownCount == "还剩 4 条")
    }

    @Test func buttonsOnlyChangeTheDemo() throws {
        let model = try downloads("failed")
        model.perform(.retry)
        #expect(model.phase == .running(.receiving))
        model.cancelAll()
        #expect(model.phase == .finished(.cancelled))
        model.dismiss()
        #expect(model.phase == .idle)
    }
}
