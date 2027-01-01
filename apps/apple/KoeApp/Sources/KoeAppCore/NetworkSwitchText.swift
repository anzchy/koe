/// The wording for switching the network: what is known first, then what to do.
extension SwitchPhase {
    public var title: String {
        switch self {
        case .idle: ""
        case .looking: "正在查看当前网络"
        case .confirming: "切换到录音卡热点？"
        case .refused: "没有开始切换"
        case .preparing: "正在打开卡热点"
        case .joining: "请加入卡热点"
        case .connected: "已连上录音卡"
        case .closing: "正在关闭卡热点"
        case .restoring: "正在检查网络"
        case .finished(let report): report.ending.title
        }
    }

    public var note: String {
        switch self {
        case .idle, .finished: ""
        case .looking: "只读取 Wi-Fi 的状态，不改变网络。"
        case .confirming: "Mac 会暂时离开当前网络。通话、远程连接和云同步可能中断。你需要自己在 Wi-Fi 菜单里加入热点，传完后 koe 会检查网络是否恢复。"
        case .refused(let refusal): refusal.note
        case .preparing: "先记下当前的网络状态，再让录音卡打开热点。"
        case .joining: "点菜单栏的 Wi-Fi 图标，选择下面的热点并输入密码。连上后 koe 会核对，需要时请你点“我已加入”。"
        case .connected: "正在通过卡热点传输。请不要切换网络。"
        case .closing: "请稍等，随后会检查网络是否恢复。"
        case .restoring: "正在等系统连回原来的网络，最多约一分钟。koe 不会替你切换。"
        }
    }
}

extension SwitchNote {
    public var text: String {
        switch self {
        case .wifiOff: "Wi-Fi 现在是关闭的。加入热点前需要先打开，结束后请自己关掉。"
        case .otherNetwork: "还有其他网络在用，例如有线网络。它不受影响，但它能上网不代表 Wi-Fi 已恢复。"
        case .vpn: "可能正在使用 VPN。建议先断开，否则可能连不上录音卡。"
        case .similarRange: "当前网络和卡热点使用相同的地址范围。结束后 koe 可能无法判断是否已恢复，需要你在 Wi-Fi 菜单里核对。"
        }
    }
}

extension SwitchRefusal {
    public var note: String {
        switch self {
        case .noAdapter: "没有找到 Wi-Fi 网卡。网络没有改变。"
        case .severalAdapters: "有多块 Wi-Fi 网卡同时打开，无法确定用哪一块。请只保留一块，再试一次。网络没有改变。"
        case .unsettled: "没有读到稳定的网络状态，例如网络正在变化，或者没有 IPv4 地址。无法记录原来的状态，请稍后再试。网络没有改变。"
        case .notRecorded: "没能在本机记录这次切换，所以没有开始。请检查磁盘空间后再试。网络没有改变。"
        }
    }
}

extension JoinStatus {
    public var text: String {
        switch self {
        case .waiting: "还没有检测到卡热点。加入后请稍等，需要时再点“我已加入”。"
        case .wifiOff: "Wi-Fi 是关闭的。请先打开 Wi-Fi。"
        case .noAddress: "已加入一个网络，还没有读到 IPv4 地址。"
        case .cannotTell: "无法判断 Wi-Fi 的状态。请确认 Wi-Fi 网卡可用，并且只打开了一块。"
        case .similarRange: "现在的地址像是卡热点，也可能是使用相同地址范围的其他网络。确认加入的是卡热点后，请点“我已加入”。"
        case .checking: "像是卡热点，正在核对是不是录音卡。"
        case .notCard: "对方不是录音卡。请在 Wi-Fi 菜单里核对热点名称。"
        case .localNetworkDenied: "koe 没有本地网络权限。请在“系统设置 > 隐私与安全性 > 本地网络”里允许，再点“我已加入”。"
        case .unreachable: "像是卡热点，但录音卡没有回应。可以点“我已加入”再核对一次。如果在用 VPN，请先断开。"
        }
    }

    public var isWarning: Bool {
        switch self {
        case .waiting, .noAddress, .checking: false
        case .wifiOff, .cannotTell, .similarRange, .notCard, .localNetworkDenied, .unreachable: true
        }
    }
}

extension SwitchEnding {
    public var title: String {
        switch self {
        case .done: "传输已结束"
        case .cancelled: "已取消"
        case .notOpened: "没能确认卡热点已打开"
        case .notJoined: "没有连上录音卡"
        case .lastTime: "上次切换网络没有结束"
        }
    }
}

extension HotspotEnd {
    public var text: String {
        switch self {
        case .closed: "已关闭"
        case .notOpened: "没有打开过"
        case .stillOpen: "仍然开着"
        case .unknown: "可能还开着，没有收到录音卡的确认"
        }
    }
}

extension SwitchAnswer {
    /// Whether the Mac is off the card's hotspot.
    public var leftText: String {
        switch self {
        case .yes: "已离开"
        case .no: "看起来还连着"
        case .unknown: "无法判断"
        }
    }
}

extension OriginalNetwork {
    public var text: String {
        switch self {
        case .confirmed: "已恢复到原来的状态"
        case .likely: "很可能已恢复。地址范围与原来相同，但 koe 不读取网络名称"
        case .different: "看起来没有恢复。地址范围或网关与原来不同"
        case .stillOnCard: "没有恢复。看起来还连着卡热点"
        case .notConnected: "没有恢复。Wi-Fi 还没有连上网络"
        case .noAddress: "无法判断。Wi-Fi 已加入网络，但没有读到 IPv4 地址"
        case .wifiOff: "没有恢复。Wi-Fi 是关闭的"
        case .wifiStillOn: "Wi-Fi 原来是关闭的，现在还开着"
        case .unknown: "无法判断，请在 Wi-Fi 菜单里核对"
        }
    }
}

extension QuitNotice {
    public var text: String {
        switch self {
        case .stopsAndCloses: "现在退出，koe 会停止当前步骤并请录音卡关闭热点，但不会确认网络是否恢复。下次启动时会再提示。"
        case .closesAgain: "录音卡还没有确认热点已关闭。退出前 koe 会再请它关闭一次，但不一定成功，也不会检查网络。下次启动时会再提示。"
        case .alreadyClosed: "卡热点没有开着，但还不能确定网络已经恢复。下次启动时会再提示。"
        case .cannotClose: "上次的切换还没有处理完。koe 现在无法关闭卡热点，请自己确认它已关闭，并检查网络。下次启动时会再提示。"
        }
    }
}

extension InternetAnswer {
    public var text: String {
        switch self {
        case .reported: "系统显示有可用的网络。koe 没有访问网站来核实"
        case .unavailable: "系统显示没有可用的网络"
        case .unknown: "无法判断"
        }
    }
}

extension SwitchReport {
    /// Whether anything is left for the user to do.
    public var needsAttention: Bool { !manualSteps.isEmpty }

    /// What the user can do. koe does not switch by itself, and does not try again.
    public var manualSteps: [String] {
        var steps: [String] = []
        if hotspot == nil || hotspot == .stillOpen || hotspot == .unknown { steps.append("确认卡热点已关闭。关不掉就重启录音卡。") }
        switch original {
        case .confirmed, .likely: break
        case .wifiStillOn: steps.append("点菜单栏的 Wi-Fi 图标，关闭 Wi-Fi。")
        default: steps.append("点菜单栏的 Wi-Fi 图标，打开 Wi-Fi，选择原来的网络。原来没有用 Wi-Fi 的，把它关掉。")
        }
        return steps.isEmpty ? [] : steps + ["回到这里，点“重新检查”。"]
    }

    /// Otherwise the Mac may join the card again whenever it is near.
    public var forgetAdvice: String? {
        hotspot == .notOpened ? nil : "如果加入过卡热点，请在“系统设置 > Wi-Fi”里忘记它，避免以后自动加入。"
    }
}

extension HotspotLoginProblem {
    public var text: String {
        switch self {
        case .name: "热点名称需要 1 到 32 个字节，一个汉字占 3 个。"
        case .phrase: "热点密码需要 8 到 63 个英文字符、数字或符号。"
        }
    }
}

extension HotspotLoginNotice {
    public var text: String {
        switch self {
        case .copied: "密码已拷贝，1 分钟后从剪贴板清除。"
        case .notSaved: "没有保存。请确认登录钥匙串已解锁，再试一次。"
        }
    }
}
