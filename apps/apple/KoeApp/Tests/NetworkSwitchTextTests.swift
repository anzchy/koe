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

    @Test func expiredCheckIsNotCalledAnInterruption() {
        #expect(SwitchEnding.expired.title.contains("过期") && SwitchEnding.expired.note?.contains("重新核对") == true)
        #expect(SwitchEnding.expired.title != SwitchEnding.hotspotLost.title && SwitchEnding.hotspotLost.note != nil)
    }

    @Test func everyStateHasItsOwnWords() {
        #expect(Set(JoinStatus.allCases.map(\.text)).count == JoinStatus.allCases.count)
        #expect(Set(SwitchRefusal.allCases.map(\.note)).count == SwitchRefusal.allCases.count)
        #expect(Set(SwitchNote.allCases.map(\.text)).count == SwitchNote.allCases.count)
        #expect(Set(SwitchEnding.allCases.map(\.title)).count == SwitchEnding.allCases.count)
    }
}
