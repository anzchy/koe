import Testing
@testable import WiFiSwitchCore

/// 只在内存里模拟；不接触系统网络。
final class FakeWiFi: WiFiControl {
    var now: Snapshot
    let original: Snapshot
    var calls: [String] = []
    var locateError: ProbeError?
    var joinError: ProbeError?
    var joinResult = onCard
    var afterJoinFailure: Snapshot?
    var rejoinError: ProbeError?
    var failPowerOff = false
    var powerOnFailures = 0
    /// 开机后系统自动加入的网络；nil 表示没有自动加入。
    var autoJoin: Snapshot?
    /// 关闭热点后，系统在第几次等待时自行连回。
    var returnsAfterPauses: Int?
    var waitsInRestore = 0
    var onPause: (() -> Void)?
    var pauses = 0
    /// 加入后的这么多次等待之内，读到的仍是原网络的旧状态。
    var staleAfterJoin = 0
    private var staleLeft = 0
    /// 系统稍后才发生的变化：等待几次之后变成什么状态。
    var lateAfterJoinError: (pauses: Int, state: Snapshot)?
    var lateAfterLeave: (pauses: Int, state: Snapshot)?
    /// 开关请求被接受，但过这么多次等待才生效。
    var powerOnDelay = 0
    var powerOffDelay = 0
    private var pending: (pauses: Int, state: Snapshot)?
    /// 模拟时钟：只有等待和检查端口会让它前进。
    var clock = 1000.0
    var portSeconds = 0.0
    /// 每次等待实际多用的时间。
    var oversleep = 0.0

    init(_ start: Snapshot) { now = start; original = start; autoJoin = start.associated ? start : nil }

    func snapshot() -> Snapshot { staleLeft > 0 ? original : now }
    func setPower(_ on: Bool) throws {
        calls.append(on ? "on" : "off")
        if !on && failPowerOff { throw ProbeError.system(domain: "fake", code: 1) }
        if on && powerOnFailures > 0 { powerOnFailures -= 1; throw ProbeError.system(domain: "fake", code: 2) }
        // 已经打开时再次打开没有作用，也不会取消尚未生效的关闭。
        if on && now.powerOn { return }
        let delay = on ? powerOnDelay : powerOffDelay
        if delay > 0 { pending = (delay, on ? idle : wifiOff); return }
        pending = nil; staleLeft = 0
        now = on ? (autoJoin ?? idle) : wifiOff
    }
    func locate(_ name: Secret) throws { calls.append("locate"); if let locateError { throw locateError } }
    func join(_ secret: Secret) throws {
        calls.append("join")
        if let joinError {
            if let afterJoinFailure { now = afterJoinFailure }
            pending = lateAfterJoinError
            throw joinError
        }
        now = joinResult
        staleLeft = staleAfterJoin
    }
    func rejoin(_ name: Secret) throws {
        calls.append("rejoin")
        if let rejoinError { throw rejoinError }
        now = original
    }
    func disassociate() { calls.append("leave"); now = idle; staleLeft = 0; pending = lateAfterLeave }
    func cardPort() -> PortResult { clock += portSeconds; return .reachable }
    func uptime() -> Double { clock }
    func pause(_ seconds: Double) {
        clock += seconds + oversleep
        pauses += 1
        onPause?()
        if staleLeft > 0 { staleLeft -= 1 }
        if let due = pending {
            pending = due.pauses > 1 ? (due.pauses - 1, due.state) : nil
            if due.pauses <= 1 { now = due.state }
        }
        if let limit = returnsAfterPauses {
            waitsInRestore += 1
            if waitsInRestore >= limit { now = original }
        }
    }
}

func session(_ wifi: FakeWiFi, _ options: Options = Options(), shown: Snapshot? = nil,
             cancelled: @escaping () -> Bool = { false }, say: @escaping (String) -> Void = { _ in }) -> Report {
    SwitchSession(control: wifi, options: options, isCancelled: cancelled, say: say)
        .run(shown: shown ?? wifi.now, target: Secret("fake-card"), secret: Secret("fake-entry"))
}

func options(_ restore: RestoreStrategy, hold: Int = 10) -> Options {
    var value = Options(); value.performSwitch = true; value.restore = restore; value.hold = hold
    return value
}

@Suite struct SessionTests {
    @Test func systemReturnsByItselfWithoutPowerCycle() {
        let wifi = FakeWiFi(home); wifi.returnsAfterPauses = 15
        let report = session(wifi, options(.wait))
        #expect(report.join == .connected && report.verdict == .likely && report.restoredBy == .wait)
        #expect(!wifi.calls.contains("off"))
        #expect(report.exitCode == 0)
    }

    @Test func waitingFallsBackToExactlyOnePowerCycle() {
        let wifi = FakeWiFi(home)
        let report = session(wifi, options(.wait))
        #expect(wifi.calls == ["locate", "join", "off", "on"])
        #expect(report.restoredBy == .powerCycle && report.verdict == .likely)
    }

    @Test func rejoiningTheCardIsReportedAndNotRepeated() {
        let wifi = FakeWiFi(home); wifi.autoJoin = onCard
        let report = session(wifi, options(.powerCycle))
        #expect(wifi.calls.filter { $0 == "off" }.count == 1)
        #expect(report.verdict == .stillOnCard && report.left == .no && report.restoredBy == nil)
        #expect(report.exitCode == 3)
    }

    @Test func missingTargetLeavesTheNetworkAlone() {
        let wifi = FakeWiFi(home); wifi.locateError = .targetNotFound
        let report = session(wifi, options(.powerCycle))
        #expect(wifi.calls == ["locate"])
        #expect(report.join == .failed(.targetNotFound) && !report.touched && report.exitCode == 1)
    }

    @Test func failedJoinThatDroppedTheNetworkIsRestored() {
        let wifi = FakeWiFi(home); wifi.joinError = .system(domain: "fake", code: 7); wifi.afterJoinFailure = idle
        let report = session(wifi, options(.powerCycle))
        #expect(report.join == .failed(.system(domain: "fake", code: 7)))
        #expect(report.verdict == .likely && report.exitCode == 1)
    }

    /// 加入报错且网络没变时不必恢复，但须连续核对若干秒后才能这样说。
    @Test func failedJoinThatKeptTheNetworkNeedsNoRestoreOnlyAfterStableReadings() {
        let wifi = FakeWiFi(home); wifi.joinError = .system(domain: "fake", code: 7)
        let report = session(wifi, options(.powerCycle))
        #expect(wifi.calls == ["locate", "join"] && report.verdict == .likely)
        #expect(report.restoredBy == .unchanged && report.exitCode == 1)
        #expect(wifi.pauses >= 5)
    }

    @Test func staleAddressAfterCancelledJoinStillRunsTheRestore() {
        let wifi = FakeWiFi(home); wifi.staleAfterJoin = 5
        let report = session(wifi, options(.wait), cancelled: { wifi.calls.contains("join") })
        #expect(wifi.calls == ["locate", "join", "off", "on"])
        #expect(report.restoredBy == .powerCycle && report.verdict == .likely && report.exitCode == 130)
        let stuck = FakeWiFi(home); stuck.staleAfterJoin = 5; stuck.autoJoin = onCard
        let second = session(stuck, options(.wait), cancelled: { stuck.calls.contains("join") })
        #expect(second.verdict == .stillOnCard && second.left == .no && second.exitCode == 3)
    }

    /// 旧地址停留得比稳定期还长，又没有读到名称：只能说无法判断。
    @Test func oldAddressThatNeverMovedIsUnknownAfterSuccessfulJoin() {
        let wifi = FakeWiFi(home); wifi.staleAfterJoin = 9999; wifi.failPowerOff = true
        let report = session(wifi, options(.wait), cancelled: { wifi.calls.contains("join") })
        #expect(report.verdict == .unknown && report.left == .unknown && report.restoredBy == nil)
        #expect(report.exitCode == 3 && report.lines.contains { $0.contains("请手动恢复") })
    }

    @Test func staleNameAfterCancelledJoinIsNotTrustedAtOnce() {
        let wifi = FakeWiFi(network("192.0.2.20", gateway: "192.0.2.1", name: "fake-home")); wifi.staleAfterJoin = 3
        let report = session(wifi, options(.powerCycle), cancelled: { wifi.calls.contains("join") })
        #expect(wifi.calls == ["locate", "join", "off", "on"] && report.restoredBy == .powerCycle)
    }

    @Test func staleIdleAfterCancelledJoinStillLeavesTheCard() {
        let wifi = FakeWiFi(idle); wifi.staleAfterJoin = 9999
        let report = session(wifi, options(.wait), cancelled: { wifi.calls.contains("join") })
        #expect(wifi.calls == ["locate", "join", "leave"] && report.verdict == .confirmed && report.exitCode == 130)
    }

    @Test func failedJoinThatConnectsSecondsLaterIsNoticed() {
        let wifi = FakeWiFi(home); wifi.joinError = .system(domain: "fake", code: 7)
        wifi.lateAfterJoinError = (5, onCard)
        let report = session(wifi, options(.powerCycle))
        #expect(wifi.calls == ["locate", "join", "off", "on"])
        #expect(report.restoredBy == .powerCycle && report.verdict == .likely && report.exitCode == 1)
        let stuck = FakeWiFi(home); stuck.joinError = .system(domain: "fake", code: 7)
        stuck.lateAfterJoinError = (5, onCard); stuck.failPowerOff = true
        let second = session(stuck, options(.powerCycle))
        #expect(second.verdict == .stillOnCard && second.exitCode == 3)
    }

    @Test func rejoiningTheCardAfterLeavingIsNotCalledRestored() {
        let wifi = FakeWiFi(idle); wifi.lateAfterLeave = (5, onCard)
        let report = session(wifi, options(.wait))
        #expect(wifi.calls == ["locate", "join", "leave"] && report.restoredBy == nil)
        #expect(report.verdict == .stillOnCard && report.left == .no && report.exitCode == 3)
        #expect(report.lines.contains { $0.contains("请手动恢复") })
    }

    @Test func stateThatKeepsChangingIsUnknown() {
        let wifi = FakeWiFi(idle)
        wifi.onPause = { [unowned wifi] in
            if wifi.calls.last == "leave" && wifi.pauses.isMultiple(of: 3) {
                wifi.now = wifi.now.associated ? idle : onCard
            }
        }
        let report = session(wifi, options(.wait))
        #expect(report.verdict == .unknown && report.left == .unknown && report.exitCode == 3)
    }

    /// 打开请求已被接受但还没生效时，读到“仍是关闭”不代表之后不会打开。
    @Test func originallyOffIsTurnedOffEvenIfPowerOnWasSlow() {
        let wifi = FakeWiFi(wifiOff); wifi.powerOnDelay = 30
        let report = session(wifi, options(.wait))
        #expect(wifi.calls == ["on", "off"] && report.join == .failed(.powerTimeout))
        #expect(report.verdict == .confirmed && report.exitCode == 1)
    }

    @Test func slowPowerOffDoesNotLeaveWiFiOff() {
        let late = FakeWiFi(home); late.powerOffDelay = 12
        let report = session(late, options(.powerCycle))
        #expect(late.calls == ["locate", "join", "off", "on", "on"])
        #expect(report.verdict == .likely && report.exitCode == 0)
        let never = FakeWiFi(home); never.powerOffDelay = 9999
        let second = session(never, options(.powerCycle))
        #expect(never.calls == ["locate", "join", "off", "on"])
        #expect(second.verdict == .stillOnCard && second.exitCode == 3)
    }

    @Test func wrongAddressAfterJoinTimesOutAndRestores() {
        let wifi = FakeWiFi(home); wifi.joinResult = other
        let report = session(wifi, options(.powerCycle))
        #expect(report.join == .failed(.cardAddressTimeout) && report.verdict == .likely)
    }

    @Test func interruptionWhileHoldingStillRestores() {
        let wifi = FakeWiFi(home); var stop = false; var pauses = 0
        wifi.onPause = { pauses += 1; if pauses == 3 { stop = true } }
        let report = session(wifi, options(.powerCycle, hold: 300), cancelled: { stop })
        #expect(report.interrupted && report.verdict == .likely && report.exitCode == 130)
        #expect(pauses < 100)
    }

    @Test func interruptionBeforeJoinTouchesNothing() {
        let wifi = FakeWiFi(home)
        let report = session(wifi, options(.powerCycle), cancelled: { true })
        #expect(!wifi.calls.contains("join") && report.interrupted && !report.touched)
    }

    /// 每次端口检查用 3 秒时，标出的仍是真实秒数，总时长也不变长。
    @Test func sampleSecondsIncludeThePortCheck() {
        let wifi = FakeWiFi(home); wifi.portSeconds = 3
        var choice = options(.powerCycle, hold: 20); choice.checkPort = true
        var heldFor = 0.0
        var lines: [String] = []
        let report = session(wifi, choice, say: { line in
            lines.append(line)
            if line.hasPrefix("已加入卡热点") { heldFor = -wifi.clock }
            if line.hasPrefix("正在核对并恢复") { heldFor += wifi.clock }
        })
        #expect(report.samples.map(\.second) == [0, 5, 10, 15])
        #expect(heldFor == 20)
        #expect(lines.contains { $0.hasPrefix("  第 15 秒：") })
    }

    /// 等待比要求的久时，标出实际秒数，而不是循环次数。
    @Test func sampleSecondsFollowTheClockWhenPausesRunLong() {
        let wifi = FakeWiFi(home); wifi.oversleep = 0.5
        let report = session(wifi, options(.powerCycle, hold: 20))
        #expect(report.samples.map(\.second) == [0, 6, 10, 15])
    }

    @Test func aRestoredEarlyEndAsksToLookAgainLater() {
        func asks(_ report: Report) -> Bool { report.lines.contains { $0.contains("等约 1 分钟") && $0.contains("Wi-Fi 菜单") } }
        let stopped = FakeWiFi(home)
        let interrupted = session(stopped, options(.powerCycle), cancelled: { stopped.calls.contains("join") })
        #expect(interrupted.exitCode == 130 && asks(interrupted))
        let refused = FakeWiFi(home); refused.joinError = .system(domain: "fake", code: 7)
        let failed = session(refused, options(.powerCycle))
        #expect(failed.exitCode == 1 && asks(failed))
        // 完成、没有动过网络，或已要求手动恢复时，不显示这一句。
        #expect(!asks(session(FakeWiFi(home), options(.powerCycle))))
        #expect(!asks(session(FakeWiFi(home), options(.powerCycle), cancelled: { true })))
        let stuck = FakeWiFi(home); stuck.failPowerOff = true
        let notRestored = session(stuck, options(.powerCycle), cancelled: { stuck.calls.contains("join") })
        #expect(notRestored.exitCode == 3 && !asks(notRestored))
    }

    @Test func originallyOffIsTurnedOffAgain() {
        let wifi = FakeWiFi(wifiOff)
        let report = session(wifi, options(.wait))
        #expect(wifi.calls == ["on", "locate", "join", "off"] && report.verdict == .confirmed)
    }

    @Test func originallyOffAndTargetMissingIsStillTurnedOff() {
        let wifi = FakeWiFi(wifiOff); wifi.locateError = .targetNotFound
        let report = session(wifi, options(.wait))
        #expect(wifi.calls == ["on", "locate", "off"] && report.touched && report.verdict == .confirmed)
    }

    @Test func originallyIdleOnlyLeavesTheCard() {
        let wifi = FakeWiFi(idle)
        let report = session(wifi, options(.wait))
        #expect(wifi.calls == ["locate", "join", "leave"] && report.verdict == .confirmed)
    }

    @Test func reassociateSucceedsOrFallsBackOnce() {
        let named = network("192.0.2.20", gateway: "192.0.2.1", name: "fake-home")
        let good = FakeWiFi(named)
        let first = session(good, options(.reassociate))
        #expect(good.calls == ["locate", "join", "rejoin"])
        #expect(first.restoredBy == .reassociate && first.verdict == .confirmed)
        let bad = FakeWiFi(named); bad.rejoinError = .system(domain: "fake", code: -3900)
        let second = session(bad, options(.reassociate))
        #expect(bad.calls == ["locate", "join", "rejoin", "off", "on"] && second.restoredBy == .powerCycle)
    }

    @Test func powerOnIsRetriedAndFailureIsReported() {
        let flaky = FakeWiFi(home); flaky.powerOnFailures = 2
        #expect(session(flaky, options(.powerCycle)).verdict == .likely)
        let dead = FakeWiFi(home); dead.powerOnFailures = 99
        let report = session(dead, options(.powerCycle))
        #expect(report.verdict == .wifiStillOff && report.exitCode == 3)
        #expect(dead.calls.filter { $0 == "on" }.count == 3)
    }

    @Test func powerOffFailureDoesNotHideThatTheCardIsStillConnected() {
        let wifi = FakeWiFi(home); wifi.failPowerOff = true
        let report = session(wifi, options(.powerCycle))
        #expect(report.verdict == .stillOnCard && report.exitCode == 3 && !wifi.calls.contains("on"))
    }

    @Test func changedStateAfterPlanRefusesToStart() {
        let wifi = FakeWiFi(other)
        let report = session(wifi, options(.wait), shown: home)
        #expect(wifi.calls.isEmpty && report.join == .failed(.stateChanged))
    }

    @Test func sameSubnetAsTheCardIsNeverCalledRestored() {
        let wifi = FakeWiFi(onCard)
        let report = session(wifi, options(.powerCycle))
        #expect(report.join == .ambiguous && report.verdict == .unknown && report.exitCode == 3)
    }

    @Test func outputNeverContainsNetworkNameOrEntry() {
        var lines: [String] = []
        let wifi = FakeWiFi(network("192.0.2.20", gateway: "192.0.2.1", name: "fake-home"))
        let report = session(wifi, options(.reassociate), say: { lines.append($0) })
        let text = (lines + report.lines).joined()
        for hidden in ["fake-home", "fake-card", "fake-entry", "192.0.2"] { #expect(!text.contains(hidden)) }
    }
}
