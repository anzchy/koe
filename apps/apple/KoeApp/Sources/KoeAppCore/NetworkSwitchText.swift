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
        case .connected: "可能已连上"
        case .confirmed: "已确认是录音卡"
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
        case .joining: "点菜单栏的 Wi-Fi 图标，选择下面的热点并输入密码。koe 会自动检测。"
        case .connected: "已连到热点上的文件服务，正在请求第一条录音。收到它的回复，才能确认对方是录音卡。请不要切换网络。"
        case .confirmed: "正在通过卡热点传输。请不要切换网络。传完后会关闭热点，再用蓝牙核对卡上原件。"
        case .closing: "请稍等，随后会检查网络是否恢复。"
        case .restoring: "正在等系统连回原来的网络，最多约一分钟。koe 不会替你切换。"
        }
    }
}

extension NetworkSwitchModel {
    /// The network of this Mac, on its own. `nil` while the page already says it.
    public var networkText: String? {
        switch phase {
        case .preparing: "还没有改变"
        case .joining: "等你加入卡热点"
        case .connected: "可能已连上卡热点"
        case .confirmed: "已连上卡热点"
        case .closing: "还没有检查是否恢复"
        case .restoring: "正在检查是否恢复"
        case .idle, .looking, .confirming, .refused, .finished: nil
        }
    }

    /// The card's hotspot, on its own.
    public var hotspotText: String? {
        switch phase {
        case .preparing: "正在打开"
        case .joining, .connected, .confirmed: "已打开"
        case .closing: "正在关闭"
        case .restoring: hotspotEnd?.text ?? "不知道是否已关闭"
        case .idle, .looking, .confirming, .refused, .finished: nil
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
        case .unsettled: "当前网络还没有稳定，无法记录原来的状态。请稍后再试。网络没有改变。"
        case .notRecorded: "没能在本机记录这次切换，所以没有开始。请检查磁盘空间后再试。网络没有改变。"
        }
    }
}

extension JoinStatus {
    public var text: String {
        switch self {
        case .waiting: "还没有检测到卡热点。"
        case .wifiOff: "Wi-Fi 是关闭的。请先打开 Wi-Fi。"
        case .noAddress: "已加入一个网络，正在等它分配地址。"
        case .cannotTell: "无法判断 Wi-Fi 的状态。请确认只有一块 Wi-Fi 网卡打开。"
        case .similarRange: "原来的网络和卡热点的地址相似，还看不出变化。加入后请点“我已加入”。"
        case .checking: "像是卡热点，正在检查能不能连上录音卡。"
        case .refused: "已到达对方，但它拒绝了连接，正在重试。如果一直这样，请在 Wi-Fi 菜单里核对热点名称。"
        case .timedOut: "录音卡没有及时回应，正在重试。请把卡靠近 Mac。如果在用 VPN，请先断开。"
        case .notOverWiFi: "不能通过 Wi-Fi 连到录音卡，正在重试。请确认 Wi-Fi 已打开，并已加入卡热点。"
        case .localNetworkDenied: "koe 没有本地网络权限，连不上录音卡。请在“系统设置 > 隐私与安全性 > 本地网络”里允许后重试：点“我已加入”。"
        case .unreachable: "没有连上录音卡，原因还不能确定，正在重试。如果在用 VPN，请先断开。"
        }
    }

    public var isWarning: Bool {
        switch self {
        case .waiting, .noAddress, .checking: false
        case .wifiOff, .cannotTell, .similarRange, .refused, .timedOut, .notOverWiFi, .localNetworkDenied, .unreachable: true
        }
    }
}

extension SwitchEnding {
    public var title: String {
        switch self {
        case .done: "传输已结束"
        case .cancelled: "已取消"
        case .notOpened: "卡热点没有打开"
        case .notJoined: "没有连上录音卡"
        case .expired: "核对已过期，没有传输"
        case .hotspotLost: "卡热点提前关闭"
        case .lastTime: "上次切换网络没有结束"
        }
    }

    /// What the title alone does not explain.
    public var note: String? {
        switch self {
        case .expired: "从核对清单到打开热点间隔太久，卡上可能已有变化。请回到录音卡页，重新核对后再试。"
        case .hotspotLost: "录音卡自己关闭了热点，或者和它的蓝牙连接断开了。"
        case .done, .cancelled, .notOpened, .notJoined, .lastTime: nil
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
        case .different: "没有恢复。现在连着另一个网络"
        case .stillOnCard: "没有恢复。看起来还连着卡热点"
        case .notConnected: "没有恢复。Wi-Fi 还没有连上网络"
        case .wifiOff: "没有恢复。Wi-Fi 是关闭的"
        case .wifiStillOn: "Wi-Fi 原来是关闭的，现在还开着"
        case .unknown: "无法判断，请在 Wi-Fi 菜单里核对"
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
