public enum RestoreStrategy: String, Sendable {
    /// 关掉卡热点后等系统自己连回；超时后开关一次 Wi-Fi。
    case wait
    /// 直接开关一次 Wi-Fi，让系统自动加入已保存的网络。
    case powerCycle = "power-cycle"
    /// 用公开接口加入原网络且不提供密码；失败后开关一次 Wi-Fi。
    case reassociate
}

/// 固定文字，绝不带上用户输入：误把密码写进参数时也不会被再次打印。
public struct UsageError: Error, CustomStringConvertible {
    public let description: String
    public static let help = """
    用法：wifi-switch-probe [--interface 接口]
          wifi-switch-probe --switch [--restore wait|power-cycle|reassociate] [--hold 10...600]
                            [--check-port] [--allow-vpn] [--interface 接口]
    不带 --switch 时只读取状态并显示计划。网络名称和密码只在提示时输入，不能写成参数。
    """
}

public struct Options: Equatable, Sendable {
    public var performSwitch = false
    public var restore = RestoreStrategy.wait
    public var hold = 30
    public var checkPort = false
    public var allowVPN = false
    public var interface: String?

    public init() {}

    public init(arguments: [String]) throws {
        var rest = arguments[...]
        var needsSwitch = false
        func value() throws -> String {
            guard let next = rest.popFirst() else { throw UsageError(description: "选项缺少取值") }
            return next
        }
        while let argument = rest.popFirst() {
            switch argument {
            case "--switch": performSwitch = true
            case "--check-port": checkPort = true; needsSwitch = true
            case "--allow-vpn": allowVPN = true; needsSwitch = true
            case "--restore":
                guard let strategy = RestoreStrategy(rawValue: try value()) else {
                    throw UsageError(description: "--restore 的取值无效")
                }
                restore = strategy; needsSwitch = true
            case "--hold":
                guard let seconds = Int(try value()), (10...600).contains(seconds) else {
                    throw UsageError(description: "--hold 须为 10 到 600 的整数")
                }
                hold = seconds; needsSwitch = true
            case "--interface":
                let name = try value()
                guard name.hasPrefix("en"), name.count > 2, name.dropFirst(2).allSatisfy({ "0123456789".contains($0) }) else {
                    throw UsageError(description: "--interface 须为 en 加数字")
                }
                interface = name
            default: throw UsageError(description: "有无法识别的参数（内容不显示）")
            }
        }
        if needsSwitch && !performSwitch { throw UsageError(description: "该选项须与 --switch 一起使用") }
    }
}

public func switchBlockers(_ state: Snapshot, options: Options, remoteSession: Bool, interfaceCount: Int) -> [String] {
    var reasons: [String] = []
    if remoteSession { reasons.append("当前是远程登录，切换网络会断开控制。请在本机操作。") }
    if interfaceCount > 1 && options.interface == nil { reasons.append("有多块 Wi-Fi 网卡，请用 --interface 指定一块。") }
    if state.vpnSuspected && !options.allowVPN {
        reasons.append("可能正在使用 VPN。请先断开；专门测试 VPN 时再加 --allow-vpn。")
    }
    if options.restore == .reassociate && state.name == nil {
        reasons.append("reassociate 需要读到原网络名称，这次没有读到。请改用 wait 或 power-cycle。")
    }
    return reasons
}

/// 只描述类别，不含网络名称和地址。
public func planLines(_ state: Snapshot, options: Options) -> [String] {
    func yesNo(_ value: Bool) -> String { value ? "是" : "否" }
    var lines = [
        "当前状态（只读）",
        "  Wi-Fi 已打开：\(yesNo(state.powerOn))；已加入网络：\(yesNo(state.associated))",
        "  能否读到网络名称：\(yesNo(state.name != nil))（名称本身不显示）",
        "  已有 IPv4 地址：\(yesNo(state.address.map { !$0.isLinkLocal } ?? false))；读到网关：\(yesNo(!state.gateways.isEmpty))",
        "  其他网络接口在用（如有线）：\(yesNo(state.otherNetworkActive))；可能有 VPN：\(yesNo(state.vpnSuspected))",
        "  系统要求管理员批准：换网络 \(yesNo(state.adminForJoin))，开关 Wi-Fi \(yesNo(state.adminForPower))"
    ]
    if state.place() == .cardLike {
        lines.append("  注意：当前网络与卡热点网段相同，或者已经连着卡热点。实验无法可靠判断是否离开和恢复。")
    }
    lines.append("计划")
    if !state.powerOn { lines.append("  - 打开 Wi-Fi") }
    lines += ["  - 扫描并加入卡热点，最多等 20 秒取得地址", "  - 保持 \(options.hold) 秒，每 5 秒记录一次连接情况"]
    if options.checkPort { lines.append("  - 每次记录时尝试连接卡的文件端口，连上即断开，不发送数据") }
    if !state.powerOn {
        lines.append("  - 结束后关闭 Wi-Fi")
    } else if !state.associated {
        lines.append("  - 结束后断开卡热点，保持 Wi-Fi 打开")
    } else {
        switch options.restore {
        case .wait: lines.append("  - 结束后等系统自己连回，最多 45 秒；不行就开关一次 Wi-Fi")
        case .powerCycle: lines.append("  - 结束后开关一次 Wi-Fi，由系统连回")
        case .reassociate: lines.append("  - 结束后不提供密码，尝试直接加入原网络；不行就开关一次 Wi-Fi")
        }
    }
    lines.append("  - 恢复后每秒核对一次，连续 \(SwitchSession.stableReads) 次一致才算恢复")
    return lines
}
