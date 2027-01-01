import Foundation
import KoeProtocol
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
            #expect(!text.title(phase).isEmpty && !text.note(phase, saved: 1, total: 3).isEmpty)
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
        #expect(text.note(.running(.checking), saved: 0, total: 1).contains("还没有开始传输"))
    }

    // Internal words, a file path or an address would mean nothing to a reader.
    @Test func wordingIsPlainChinese() {
        let all = phases.flatMap { [text.title($0), text.note($0, saved: 1, total: 3)] }
        for line in all {
            #expect(line.range(of: "[A-Za-z]{2,}", options: .regularExpression).map { ["koe", "Mac"].contains(String(line[$0])) } ?? true)
            #expect(!line.contains("/"))
        }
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
