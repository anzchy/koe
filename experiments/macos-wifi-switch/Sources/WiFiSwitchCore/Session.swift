public enum ProbeError: Error, Equatable, Sendable, CustomStringConvertible {
    case targetNotFound, targetAmbiguous, cardAddressTimeout, powerTimeout, cancelled, stateChanged
    /// 只保留域和代码；系统错误文字可能带网络名称。
    case system(domain: String, code: Int)

    public var description: String {
        switch self {
        case .targetNotFound: "没有扫描到目标热点"
        case .targetAmbiguous: "扫描到多个网络且读不到名称，不能确定加入哪一个"
        case .cardAddressTimeout: "没有在 20 秒内取得卡热点网段的地址"
        case .powerTimeout: "Wi-Fi 没有按时打开"
        case .cancelled: "已中断"
        case .stateChanged: "网络状态与显示计划时不同，没有开始切换"
        case let .system(domain, code): "系统接口返回错误 \(domain) \(code)"
        }
    }
}

public enum PortResult: String, Sendable {
    case reachable = "可连接", unreachable = "连不上", denied = "被本地网络权限拦截", notChecked = "未检查"
}

public protocol WiFiControl {
    func snapshot() -> Snapshot
    func setPower(_ on: Bool) throws
    /// 扫描并记住目标，不改变连接。
    func locate(_ name: Secret) throws
    func join(_ secret: Secret) throws
    /// 不提供密码，尝试加入原网络。
    func rejoin(_ name: Secret) throws
    func disassociate()
    func cardPort() -> PortResult
    func pause(_ seconds: Double)
    /// 只增不减的秒数，只用来算间隔。
    func uptime() -> Double
}

public enum JoinOutcome: Equatable, Sendable { case connected, ambiguous, failed(ProbeError) }

public enum RestoreStep: String, Sendable {
    case unchanged = "不需要操作，已是原状态"
    case turnOff = "关闭 Wi-Fi"
    case leave = "断开卡热点"
    case wait = "系统自己连回"
    case powerCycle = "开关一次 Wi-Fi"
    case reassociate = "不提供密码直接加入原网络"
}

/// `second`：从确认加入到开始这次读取，实际过去的整秒数。
public struct Sample: Equatable, Sendable { public let second: Int; public let onCard: Bool; public let port: PortResult }

public struct Report: Sendable {
    public var join: JoinOutcome
    public var samples: [Sample] = []
    public var interrupted = false
    /// 是否执行过可能改变网络的步骤。
    public var touched = false
    public var restoredBy: RestoreStep?
    public var verdict = RestoreVerdict.unknown
    public var left = Answer.unknown

    public var exitCode: Int32 {
        if touched && !verdict.acceptable { return 3 }
        if interrupted { return 130 }
        if case .failed = join { return 1 }
        return 0
    }

    public var lines: [String] {
        var lines = ["结果"]
        switch join {
        case .connected: lines.append("  加入卡热点：成功")
        case .ambiguous: lines.append("  加入卡热点：接口报告成功，但原网络同网段，无法用地址证明")
        case let .failed(error): lines.append("  加入卡热点：失败，\(error)")
        }
        if !samples.isEmpty {
            lines.append("  保持期间：共记录 \(samples.count) 次，\(samples.filter(\.onCard).count) 次仍在卡热点网段")
        }
        guard touched else { return lines + ["  没有执行会改变网络的步骤。"] }
        lines += ["  已离开卡热点：\(left.rawValue)", "  原网络：\(verdict.rawValue)",
                  "  起作用的恢复方式：\(restoredBy?.rawValue ?? "无")", "  互联网是否可用：没有检查"]
        if !verdict.acceptable {
            lines += Self.manualSteps
        } else if exitCode != 0 {
            lines.append("请等约 1 分钟，再到 Wi-Fi 菜单核对：系统可能稍后才完成切换。")
        }
        return lines
    }

    static let manualSteps = [
        "请手动恢复（程序不会再次切换）：",
        "  1. 关闭卡热点；关不掉就重启录音卡。",
        "  2. 点菜单栏的 Wi-Fi 图标，打开 Wi-Fi，选择原来的网络。",
        "  3. 如果原来 Wi-Fi 是关闭的，把它关掉。",
        "  4. 在“系统设置 > Wi-Fi”里打开卡热点的详情，选“忘记此网络”。"
    ]
}

struct Reading: Equatable { let verdict: RestoreVerdict; let left: Answer }

/// 切换开始后的所有读数都经过这里，记住哪些请求已被接受、地址是否真的变过。
private final class Watch {
    let control: any WiFiControl
    let original: Snapshot
    let target: Secret
    /// 是否执行过可能改变网络的步骤。
    var touched = false
    var powerOnAccepted = false
    var joinAccepted = false
    private var moved = false

    init(control: any WiFiControl, original: Snapshot, target: Secret) {
        self.control = control; self.original = original; self.target = target
    }

    func look() -> Snapshot {
        let now = control.snapshot()
        // 只看开关和地址：加入途中可能短暂显示未加入，而地址仍是旧的。
        if touched && (!now.powerOn || now.address != original.address) { moved = true }
        return now
    }

    func reading() -> Reading {
        let now = look()
        let verdict = restoreVerdict(original: original, now: now)
        // 加入已成功、没有名称、地址却从未变过：读到的可能是旧地址，不能证明回来了或离开了卡。
        if joinAccepted && !moved && now.associated && now.name == nil {
            return Reading(verdict: verdict.acceptable ? .unknown : verdict, left: .unknown)
        }
        return Reading(verdict: verdict, left: leftCard(original: original, now: now, target: target))
    }
}

public struct SwitchSession {
    /// 系统异步更新状态，旧读数可能停留数秒。这个次数是估计值，须由实测校正。
    static let stableReads = 10

    let control: any WiFiControl
    let options: Options
    let isCancelled: () -> Bool
    let say: (String) -> Void

    public init(control: any WiFiControl, options: Options, isCancelled: @escaping () -> Bool,
                say: @escaping (String) -> Void) {
        self.control = control; self.options = options; self.isCancelled = isCancelled; self.say = say
    }

    public func run(shown: Snapshot, target: Secret, secret: Secret) -> Report {
        let original = control.snapshot()
        var report = Report(join: .failed(.cancelled))
        guard original.sameState(as: shown) else {
            report.join = .failed(.stateChanged)
            return report
        }
        let watch = Watch(control: control, original: original, target: target)
        do {
            report.join = try connect(watch, target: target, secret: secret)
            say("已加入卡热点，保持 \(options.hold) 秒。")
            try hold(watch, samples: &report.samples)
        } catch let error as ProbeError {
            if error == .cancelled { report.interrupted = true }
            // 已经加入后才中断时，保留“加入成功”这一事实。
            if report.join == .failed(.cancelled) { report.join = .failed(error) }
        } catch {
            report.join = .failed(.system(domain: "unexpected", code: 0))
        }
        report.touched = watch.touched
        if watch.touched {
            say("正在核对并恢复网络，请不要关闭窗口。")
            let done = restore(watch)
            report.restoredBy = done?.step
            // 没有恢复成功时也要稳定后才下结论；一直在变就是无法判断。
            let last = done?.reading ?? stable(watch, within: Self.stableReads) { _ in true }
            report.verdict = last?.verdict ?? .unknown
            report.left = last?.left ?? .unknown
        }
        // 收尾期间再次按下中断也要如实记录。
        if isCancelled() { report.interrupted = true }
        return report
    }

    private func connect(_ watch: Watch, target: Secret, secret: Secret) throws -> JoinOutcome {
        try checkCancelled()
        if !watch.original.powerOn {
            watch.touched = true
            try control.setPower(true)
            watch.powerOnAccepted = true
            guard try poll(seconds: 10, cancellable: true, until: { watch.look().powerOn }) else {
                throw ProbeError.powerTimeout
            }
        }
        say("正在扫描……（按 Ctrl-C 后须等当前步骤结束，其间可能没有输出）")
        try control.locate(target)
        try checkCancelled()
        // 先标记再调用：接口报错时也可能已经断开原网络。
        watch.touched = true
        say("正在加入……（按 Ctrl-C 后须等当前步骤结束，随后会自动恢复，请不要强制结束）")
        try control.join(secret)
        watch.joinAccepted = true
        var evidence = CardEvidence.absent
        guard try poll(seconds: 20, cancellable: true, until: {
            evidence = cardEvidence(original: watch.original, now: watch.look())
            return evidence != .absent
        }) else { throw ProbeError.cardAddressTimeout }
        return evidence == .ambiguous ? .ambiguous : .connected
    }

    private func hold(_ watch: Watch, samples: inout [Sample]) throws {
        // 按时钟计时，不数循环次数：一次端口检查最多要 3 秒，等待也可能比要求的久。
        let start = control.uptime()
        var next = 0
        while true {
            try checkCancelled()
            let second = Int(control.uptime() - start)
            if second >= options.hold { return }
            if second >= next {
                next = (second / 5 + 1) * 5
                let on = cardEvidence(original: watch.original, now: watch.look()) != .absent
                let sample = Sample(second: second, onCard: on, port: options.checkPort ? control.cardPort() : .notChecked)
                samples.append(sample)
                say("  第 \(second) 秒：卡热点网段 \(on ? "是" : "否")；文件端口 \(sample.port.rawValue)")
            }
            control.pause(1)
        }
    }

    /// 关闭最多一次，不反复切换。收尾不理会中断。只有稳定读到原状态才返回结果。
    private func restore(_ watch: Watch) -> (step: RestoreStep, reading: Reading)? {
        let original = watch.original
        func settle(_ step: RestoreStep, _ seconds: Int) -> (step: RestoreStep, reading: Reading)? {
            stable(watch, within: seconds) { $0.verdict.acceptable }.map { (step: step, reading: $0) }
        }

        // 请求已被接受时，读到原状态可能只是还没生效，不能当作“不需要操作”。
        let mayBeLate = original.associated ? false : watch.joinAccepted || watch.powerOnAccepted
        if !mayBeLate, let done = settle(.unchanged, 1) { return done }
        if !original.powerOn {
            attempt("关闭 Wi-Fi") { try control.setPower(false) }
            return settle(.turnOff, 10)
        }
        if !original.associated {
            control.disassociate()
            return settle(.leave, 10)
        }
        switch options.restore {
        case .wait:
            say("请现在关闭卡热点。等待系统自己连回，最多约 1 分钟。")
            if let done = settle(.wait, 45) { return done }
        case .reassociate:
            if let name = original.name, attempt("直接加入原网络", { try control.rejoin(name) }),
               let done = settle(.reassociate, 20) { return done }
        case .powerCycle: break
        }
        say("开关一次 Wi-Fi。")
        let accepted = attempt("关闭 Wi-Fi") { try control.setPower(false) }
        if waitForPowerOff(watch) {
            turnOn()
        } else if accepted {
            // 关闭已被接受但迟迟没有生效：先要求保持打开；之后若仍被关闭，再打开。
            turnOn()
            if waitForPowerOff(watch) { turnOn() }
        } else {
            return nil
        }
        return settle(.powerCycle, 45)
    }

    private func waitForPowerOff(_ watch: Watch) -> Bool {
        (try? poll(seconds: 10, cancellable: false, until: { !watch.look().powerOn })) ?? false
    }

    /// 原来是打开的，不能因一次失败就让 Wi-Fi 停在关闭状态。
    private func turnOn() {
        for _ in 0..<3 {
            if attempt("打开 Wi-Fi", { try control.setPower(true) }) { return }
            control.pause(2)
        }
    }

    /// 每秒读一次，同一结果连续读到 `stableReads` 次才返回。期限到时若正在连续，允许数完，所以总能结束。
    private func stable(_ watch: Watch, within seconds: Int, accept: (Reading) -> Bool) -> Reading? {
        var last: Reading?
        var count = 0
        for second in 1...(seconds + Self.stableReads) {
            let now = watch.reading()
            if accept(now) {
                count = now == last ? count + 1 : 1
                last = now
            } else {
                count = 0
                last = nil
            }
            if count >= Self.stableReads { return now }
            if second >= seconds && count == 0 { return nil }
            control.pause(1)
        }
        return nil
    }

    @discardableResult
    private func attempt(_ label: String, _ body: () throws -> Void) -> Bool {
        do { try body(); return true } catch {
            say("  \(label)失败：\((error as? ProbeError)?.description ?? "未知错误")")
            return false
        }
    }

    private func poll(seconds: Int, cancellable: Bool, until done: () -> Bool) throws -> Bool {
        for _ in 0..<seconds {
            if cancellable { try checkCancelled() }
            if done() { return true }
            control.pause(1)
        }
        return done()
    }

    private func checkCancelled() throws { if isCancelled() { throw ProbeError.cancelled } }
}
