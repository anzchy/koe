/// The wording for switching the network: what is known first, then what to do.
extension SwitchPhase {
    public var title: String {
        switch self {
        case .idle: ""
        case .enteringLogin: "先存好热点名称和密码"
        case .looking: "正在查看当前网络"
        case .confirming: "切换到录音卡热点？"
        case .refused: "没有开始切换"
        case .preparing: "正在打开卡热点"
        case .joining(let status): status.title
        case .connected: "可能已连上"
        case .confirmed: "已确认是录音卡"
        case .closing: "正在关闭卡热点"
        case .restoring: "正在检查网络"
        case .finished(let report): report.title
        }
    }

    public var note: String {
        switch self {
        case .idle, .finished: ""
        case .enteringLogin: "加入卡热点时要用到它们。存好之后才会核对卡上清单，可以慢慢输入。现在还没有开始快传，网络也没有改变。"
        case .looking: "只读取 Wi-Fi 的状态，不改变网络。"
        case .confirming: "Mac 会暂时离开当前网络。通话、远程连接和云同步可能中断。你需要自己在 Wi-Fi 菜单里加入热点，传完后 koe 会检查网络是否恢复。"
        case .refused(let refusal): refusal.note
        case .preparing: "先记下当前的网络状态，再让录音卡打开热点。"
        case .joining(let status): status.guide
        case .connected: "对方的文件端口可以连接，正在请求第一条录音。收到有效的回复，才能确认对方是录音卡。请不要切换网络。"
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
        case .joining(let status): status.networkText
        case .connected: "可能已连上卡热点"
        case .confirmed: "已连上卡热点"
        case .closing: "还没有检查是否恢复"
        case .restoring: "正在检查是否恢复"
        case .idle, .enteringLogin, .looking, .confirming, .refused, .finished: nil
        }
    }

    /// The card's hotspot, on its own.
    public var hotspotText: String? {
        switch phase {
        case .preparing: "正在打开"
        case .joining, .connected, .confirmed: "已打开"
        case .closing: "正在关闭"
        case .restoring: hotspotEnd?.text ?? "不知道是否已关闭"
        case .idle, .enteringLogin, .looking, .confirming, .refused, .finished: nil
        }
    }
}

extension SwitchMoment {
    /// What VoiceOver reads when `earlier` has become this, or `nil`. Without an earlier one the
    /// window has just opened. Each step once; while waiting, only what the user has to act on.
    public func announcement(after earlier: SwitchMoment?) -> String? {
        guard phase != earlier?.phase else {
            guard failedClearings != earlier?.failedClearings, case .finished(let report) = phase else { return nil }
            return report.markerNote
        }
        var parts = [phase.title]
        switch phase {
        case .idle: return nil
        case .joining(let status):
            if case .joining = earlier?.phase { return status.isWarning ? status.text : nil }
        case .enteringLogin, .confirming:
            if isLoginUnreadable { parts.append(HotspotLoginModel.unreadableText) }
        case .finished(let report):
            parts.append(report.original.text)
            if markerRemains { parts.append(report.markerNote) }
        default: break
        }
        return parts.joined(separator: "。")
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
    var title: String {
        switch self {
        case .waiting, .wifiOff, .cannotTell: "请加入卡热点"
        case .noAddress: "正在等待网络地址"
        case .similarRange: "请确认加入的是卡热点"
        case .checking: "正在检查连接"
        case .refused, .timedOut, .notOverWiFi, .localNetworkDenied, .unreachable: "还没有连上录音卡"
        }
    }

    var guide: String {
        switch self {
        case .waiting, .wifiOff, .cannotTell:
            "点菜单栏的 Wi-Fi 图标，选择下面的热点并输入密码。连上后 koe 会检查能不能连到录音卡，需要时请你点“我已加入”。"
        case .checking: "请不要切换网络。能连到录音卡，就会请求第一条录音。"
        case .noAddress, .similarRange, .refused, .timedOut, .notOverWiFi, .localNetworkDenied, .unreachable:
            "如果加入的不是下面的热点，请点菜单栏的 Wi-Fi 图标改选。"
        }
    }

    /// The network of this Mac, on its own.
    var networkText: String {
        switch self {
        case .waiting: "等你加入卡热点"
        case .wifiOff: "Wi-Fi 是关闭的"
        case .noAddress: "已加入一个网络，还没有地址"
        case .cannotTell: "无法判断"
        case .similarRange: "可能已加入卡热点，等你确认"
        case .checking: "可能已加入卡热点"
        case .refused, .timedOut, .notOverWiFi, .localNetworkDenied, .unreachable: "还没有连上录音卡"
        }
    }

    public var text: String {
        switch self {
        case .waiting: "还没有检测到卡热点。加入后请稍等，需要时再点“我已加入”。"
        case .wifiOff: "Wi-Fi 是关闭的。请先打开 Wi-Fi。"
        case .noAddress: "已加入一个网络，还没有读到 IPv4 地址。"
        case .cannotTell: "无法判断 Wi-Fi 的状态。请确认 Wi-Fi 网卡可用，并且只打开了一块。"
        case .similarRange: "现在的地址像是卡热点，也可能是使用相同地址范围的其他网络。确认加入的是卡热点后，请点“我已加入”。"
        case .checking: "像是卡热点，正在检查能不能连到录音卡。"
        case .refused: "对方拒绝了连接。请在 Wi-Fi 菜单里核对热点名称，再点“我已加入”检查一次。"
        case .timedOut: "没有及时收到回应。请把录音卡靠近 Mac，再点“我已加入”检查一次。如果在用 VPN，请先断开。"
        case .notOverWiFi: "不能通过 Wi-Fi 连到录音卡。请确认 Wi-Fi 已打开，并已加入卡热点，再点“我已加入”检查一次。"
        case .localNetworkDenied: "koe 没有本地网络权限，连不上录音卡。请在“系统设置 > 隐私与安全性 > 本地网络”里允许后重试：点“我已加入”。"
        case .unreachable: "没有连上录音卡，原因还不能确定。可以点“我已加入”再检查一次。如果在用 VPN，请先断开。"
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
        case .notOpened: "没能确认卡热点已打开"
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
        case .cannotClose: "网络切换还没有处理完。koe 现在无法关闭卡热点，请自己确认它已关闭，并检查网络。下次启动时会再提示。"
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
    /// When no command to open the hotspot can have reached the card, that is certain.
    public var title: String { ending == .notOpened && hotspot == .notOpened ? "卡热点没有打开" : ending.title }

    /// Whether anything is left for the user to do.
    public var needsAttention: Bool { !manualSteps.isEmpty }

    public var finishTitle: String { needsAttention ? "已处理好，结束" : "完成" }
    public var markerNote: String { "没能清除这次切换的记录，下次启动时还会提示。可以再点一次“\(finishTitle)”。" }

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

extension HotspotLoginModel {
    public nonisolated static let unreadableText = "读不到本机钥匙串。请确认登录钥匙串已解锁，并允许 koe 读取。"

    /// Read by VoiceOver when it changes.
    public var announcement: Announcement? {
        guard let text = state == .unreadable ? Self.unreadableText : notice?.text else { return nil }
        return Announcement(text: text, isImportant: state == .unreadable || notice?.isWarning == true, number: results)
    }
}

extension HotspotLoginNotice {
    public var text: String {
        switch self {
        case .copied: "密码已拷贝，1 分钟后从剪贴板清除。"
        case .saved: "热点名称和密码已存入本机钥匙串。"
        case .notSaved: "没有保存。请确认登录钥匙串已解锁，再试一次。"
        case .replaced: "已换成新的热点名称和密码。"
        case .notReplaced: "没有保存，原来的热点名称和密码没有改动。请确认登录钥匙串已解锁，再试一次。"
        case .kept: "原来保存的热点名称和密码没有改动。"
        }
    }

    public var isWarning: Bool { self == .notSaved || self == .notReplaced }
}

extension HotspotLoginLock {
    public var text: String {
        switch self {
        case .switching: "正在切换网络，现在不能修改热点名称和密码。如果密码不对，请先取消这次切换，结束后再重新输入。"
        case .transferring: "正在下载，现在不能修改热点名称和密码。下载暂停或结束后就可以。"
        }
    }
}

extension String {
    /// A line may end after an ordinary hyphen, but not after this one.
    public var keepingWiFiTogether: String { replacing("Wi-Fi", with: "Wi\u{2011}Fi") }
}
