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

    init(_ start: Snapshot) { now = start; original = start; autoJoin = start.associated ? start : nil }

    func snapshot() -> Snapshot { now }
    func setPower(_ on: Bool) throws {
        calls.append(on ? "on" : "off")
        if !on && failPowerOff { throw ProbeError.system(domain: "fake", code: 1) }
        if on && powerOnFailures > 0 { powerOnFailures -= 1; throw ProbeError.system(domain: "fake", code: 2) }
        now = on ? (autoJoin ?? idle) : wifiOff
    }
    func locate(_ name: Secret) throws { calls.append("locate"); if let locateError { throw locateError } }
    func join(_ secret: Secret) throws {
        calls.append("join")
        if let joinError { if let afterJoinFailure { now = afterJoinFailure }; throw joinError }
        now = joinResult
    }
    func rejoin(_ name: Secret) throws {
        calls.append("rejoin")
        if let rejoinError { throw rejoinError }
        now = original
    }
    func disassociate() { calls.append("leave"); now = idle }
    func cardPort() -> PortResult { .reachable }
    func pause(_ seconds: Double) {
        onPause?()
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

    @Test func failedJoinThatKeptTheNetworkNeedsNoRestore() {
        let wifi = FakeWiFi(home); wifi.joinError = .system(domain: "fake", code: 7)
        let report = session(wifi, options(.powerCycle))
        #expect(wifi.calls == ["locate", "join"] && report.verdict == .likely)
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
