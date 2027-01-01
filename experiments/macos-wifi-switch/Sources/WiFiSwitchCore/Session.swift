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
        if !verdict.acceptable { lines += Self.manualSteps }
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

public struct SwitchSession {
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
        do {
            report.join = try connect(original, target: target, secret: secret, touched: &report.touched)
            say("已加入卡热点，保持 \(options.hold) 秒。")
            try hold(original, samples: &report.samples)
        } catch let error as ProbeError {
            if error == .cancelled { report.interrupted = true }
            // 已经加入后才中断时，保留“加入成功”这一事实。
            if report.join == .failed(.cancelled) { report.join = .failed(error) }
        } catch {
            report.join = .failed(.system(domain: "unexpected", code: 0))
        }
        if report.touched { report.restoredBy = restore(original) }
        let now = control.snapshot()
        report.verdict = restoreVerdict(original: original, now: now)
        report.left = leftCard(original: original, now: now, target: target)
        // 收尾期间再次按下中断也要如实记录。
        if isCancelled() { report.interrupted = true }
        return report
    }

    private func connect(_ original: Snapshot, target: Secret, secret: Secret, touched: inout Bool) throws -> JoinOutcome {
        try checkCancelled()
        if !original.powerOn {
            touched = true
            try control.setPower(true)
            guard try poll(seconds: 10, cancellable: true, until: { control.snapshot().powerOn }) else {
                throw ProbeError.powerTimeout
            }
        }
        say("正在扫描……")
        try control.locate(target)
        try checkCancelled()
        // 先标记再调用：接口报错时也可能已经断开原网络。
        touched = true
        say("正在加入……")
        try control.join(secret)
        guard try poll(seconds: 20, cancellable: true, until: {
            cardEvidence(original: original, now: control.snapshot()) != .absent
        }) else { throw ProbeError.cardAddressTimeout }
        return cardEvidence(original: original, now: control.snapshot()) == .ambiguous ? .ambiguous : .connected
    }

    private func hold(_ original: Snapshot, samples: inout [Sample]) throws {
        for second in 0..<options.hold {
            try checkCancelled()
            if second.isMultiple(of: 5) {
                let on = cardEvidence(original: original, now: control.snapshot()) != .absent
                let sample = Sample(second: second, onCard: on, port: options.checkPort ? control.cardPort() : .notChecked)
                samples.append(sample)
                say("  第 \(second) 秒：卡热点网段 \(on ? "是" : "否")；文件端口 \(sample.port.rawValue)")
            }
            control.pause(1)
        }
    }

    /// 每种方式最多一次，不反复切换。收尾不理会中断。
    private func restore(_ original: Snapshot) -> RestoreStep? {
        func settled() -> Bool { restoreVerdict(original: original, now: control.snapshot()).acceptable }
        func wait(_ seconds: Int) -> Bool { (try? poll(seconds: seconds, cancellable: false, until: settled)) ?? false }

        if settled() { return .unchanged }
        say("正在恢复，请不要关闭窗口。")
        if !original.powerOn {
            attempt("关闭 Wi-Fi") { try control.setPower(false) }
            return wait(10) ? .turnOff : nil
        }
        if !original.associated {
            control.disassociate()
            return wait(10) ? .leave : nil
        }
        switch options.restore {
        case .wait:
            say("请现在关闭卡热点。等待系统自己连回，最多 45 秒。")
            if wait(45) { return .wait }
        case .reassociate:
            if let name = original.name, attempt("直接加入原网络", { try control.rejoin(name) }), wait(20) {
                return .reassociate
            }
        case .powerCycle: break
        }
        say("开关一次 Wi-Fi。")
        attempt("关闭 Wi-Fi") { try control.setPower(false) }
        _ = try? poll(seconds: 10, cancellable: false, until: { !control.snapshot().powerOn })
        if control.snapshot().powerOn { return nil }
        // 原来是打开的，不能因一次失败就让 Wi-Fi 停在关闭状态。
        for _ in 0..<3 {
            if attempt("打开 Wi-Fi", { try control.setPower(true) }) { break }
            control.pause(2)
        }
        return wait(45) ? .powerCycle : nil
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
