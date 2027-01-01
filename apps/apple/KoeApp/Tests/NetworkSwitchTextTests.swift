import Foundation
import Testing
@testable import KoeAppCore

@MainActor @Suite struct NetworkSwitchTextTests {
    private func report(_ original: OriginalNetwork, left: SwitchAnswer = .yes, hotspot: HotspotEnd? = .closed,
                        internet: InternetAnswer = .reported) -> SwitchReport {
        SwitchReport(ending: .done, hotspot: hotspot, left: left, original: original, internet: internet)
    }

    @Test func onlyAConfirmedStateIsCalledRestored() {
        for state in OriginalNetwork.allCases where state != .confirmed {
            #expect(!state.text.contains("已恢复") || state.text.contains("很可能"))
        }
        #expect(OriginalNetwork.likely.text.contains("很可能"))
        #expect(Set(OriginalNetwork.allCases.map(\.text)).count == OriginalNetwork.allCases.count)
    }

    @Test func internetTextSaysHowItIsKnown() {
        #expect(InternetAnswer.reported.text.contains("系统"))
        #expect(InternetAnswer.reported.text.contains("没有访问"))
    }

    @Test func manualStepsFitTheResult() {
        #expect(report(.likely).manualSteps.isEmpty)
        #expect(report(.confirmed).manualSteps.isEmpty)
        for state in OriginalNetwork.allCases where state != .likely && state != .confirmed {
            #expect(report(state).manualSteps.last?.contains("重新检查") == true)
        }
        #expect(report(.wifiStillOn).manualSteps.contains { $0.contains("关闭 Wi-Fi") })
        #expect(!report(.wifiStillOn).manualSteps.contains { $0.contains("选择原来的网络") })
        // A hotspot that may be on has to be dealt with, also when the network is back.
        for state in [HotspotEnd.stillOpen, .unknown] {
            #expect(report(.likely, hotspot: state).manualSteps.first?.contains("录音卡") == true)
        }
        #expect(report(.unknown, hotspot: nil).manualSteps.first?.contains("录音卡") == true)
    }

    // #95: only a real reply names the card.
    @Test func onlyAConfirmedReplyIsCalledTheCard() {
        #expect(SwitchPhase.connected.title == "可能已连上")
        #expect(SwitchPhase.confirmed.title == "已确认是录音卡")
        #expect(SwitchPhase.connected.note.contains("才能确认"))
        #expect(JoinStatus.localNetworkDenied.text.contains("允许后重试"))
    }

    // #115: the title, the guide and the line about the network are read together.
    @Test func joiningStatesDoNotContradictThemselves() {
        for status in JoinStatus.allCases {
            let phase = SwitchPhase.joining(status)
            #expect(!phase.title.isEmpty && !phase.note.isEmpty && !status.networkText.isEmpty)
            let asksToJoin = phase.title.contains("请加入") || phase.note.contains("输入密码") || status.networkText.contains("等你加入")
            switch status {
            case .waiting: #expect(asksToJoin && status.networkText == "等你加入卡热点")
            case .wifiOff, .cannotTell: #expect(!status.networkText.contains("等你加入"))
            case .noAddress, .similarRange, .checking, .refused, .timedOut, .notOverWiFi, .localNetworkDenied, .unreachable: #expect(!asksToJoin, "\(status)")
            }
        }
        #expect(JoinStatus.noAddress.networkText.contains("没有地址") && JoinStatus.checking.title.contains("正在检查"))
    }

    @Test func hotspotThatWasNeverOpenedIsNotDoubted() {
        func title(_ hotspot: HotspotEnd?) -> String {
            SwitchPhase.finished(SwitchReport(ending: .notOpened, hotspot: hotspot, left: .yes, original: .likely, internet: .reported)).title
        }
        #expect(title(.notOpened) == "卡热点没有打开")
        for hotspot in [HotspotEnd.closed, .stillOpen, .unknown, nil] { #expect(title(hotspot) == SwitchEnding.notOpened.title) }
        #expect(SwitchPhase.finished(report(.likely, hotspot: .notOpened)).title == SwitchEnding.done.title)
    }

    @Test func wiFiStaysInOnePiece() {
        #expect("关闭 Wi-Fi。Wi-Fi 快传".keepingWiFiTogether == "关闭 Wi\u{2011}Fi。Wi\u{2011}Fi 快传")
    }

    @Test func expiredCheckIsNotCalledAnInterruption() {
        #expect(SwitchEnding.expired.title.contains("过期") && SwitchEnding.expired.note?.contains("重新核对") == true)
        #expect(SwitchEnding.expired.title != SwitchEnding.hotspotLost.title && SwitchEnding.hotspotLost.note != nil)
    }

    @Test func quitNoticePromisesOnlyWhatHappens() {
        #expect(QuitNotice.stopsAndCloses.text.contains("请录音卡关闭热点"))
        #expect(QuitNotice.closesAgain.text.contains("再请") && QuitNotice.closesAgain.text.contains("不一定"))
        #expect(QuitNotice.cannotClose.text.contains("无法关闭") && QuitNotice.cannotClose.text.contains("请自己确认"))
        for notice in [QuitNotice.alreadyClosed, .cannotClose] { #expect(!notice.text.contains("请录音卡")) }
        for notice in QuitNotice.allCases { #expect(notice.text.contains("下次启动")) }
    }

    // What is not known is not stated as a fact, and nothing is promised that may not follow.
    @Test func wordsDoNotClaimMoreThanIsKnown() {
        #expect(OriginalNetwork.noAddress.text.contains("无法判断") && OriginalNetwork.noAddress.text.contains("IPv4"))
        #expect(SwitchEnding.notOpened.title.contains("没能确认")) // the card may just not have answered
        for status in JoinStatus.allCases { #expect(!status.text.contains("正在重试")) } // not when the user has to ask
        #expect(!SwitchPhase.connected.note.contains("热点上的")) // the port may be another device's
        #expect(!SwitchPhase.joining(.waiting).note.contains("自动"))
    }

    @Test func keptLoginAndLockAreExplained() {
        for notice in [HotspotLoginNotice.notReplaced, .kept] { #expect(notice.text.contains("原来") && notice.text.contains("没有改动")) }
        #expect(HotspotLoginNotice.notReplaced.isWarning && !HotspotLoginNotice.kept.isWarning)
        #expect(HotspotLoginLock.switching.text.contains("正在切换网络") && HotspotLoginLock.transferring.text.contains("正在下载"))
    }

    @Test func everyStateHasItsOwnWords() {
        #expect(Set(HotspotLoginNotice.allCases.map(\.text)).count == HotspotLoginNotice.allCases.count)
        #expect(Set(QuitNotice.allCases.map(\.text)).count == QuitNotice.allCases.count)
        #expect(Set(JoinStatus.allCases.map(\.text)).count == JoinStatus.allCases.count)
        #expect(Set(SwitchRefusal.allCases.map(\.note)).count == SwitchRefusal.allCases.count)
        #expect(Set(SwitchNote.allCases.map(\.text)).count == SwitchNote.allCases.count)
        #expect(Set(SwitchEnding.allCases.map(\.title)).count == SwitchEnding.allCases.count)
    }
}
