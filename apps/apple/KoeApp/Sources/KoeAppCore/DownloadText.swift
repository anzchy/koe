import Foundation

/// The wording for downloads: what is so, then what to do.
public struct DownloadText: Sendable {
    public init() {}

    private func size(_ bytes: UInt64) -> String { RecordingText().size(Int64(clamping: bytes)) }

    // MARK: The batch

    public func title(_ phase: DownloadPhase) -> String {
        switch phase {
        case .idle: "没有下载"
        case .running(.recovering): "正在检查上次的下载"
        case .running(.preparing): "正在核对所选录音"
        case .running(.checking): "正在核对卡上清单"
        case .running(.receiving): "正在下载"
        case .running(.saving): "正在校验并入库"
        case .running(.confirming): "正在核对卡上原件"
        case .running(.approving): "正在用蓝牙核对清单"
        case .running(.switching): "等待切换网络"
        case .running(.requesting): "正在向录音卡请求"
        case .running(.closing): "正在关闭卡热点"
        case .running(.confirmingAll): "正在核对整批原件"
        case .paused(let problem): problem.title
        case .stopping: "正在停止下载"
        case .finished(.completed): "下载完成"
        case .finished(.partial): "下载已结束"
        case .finished(.cancelled): "已取消下载"
        case .finished(.failed(let problem)): problem.title
        }
    }

    public func note(_ phase: DownloadPhase, saved: Int, unregistered: Int, total: Int, mayHotspotBeOpen: Bool = false,
                     canCloseHotspot: Bool = false) -> String {
        switch phase {
        case .idle: ""
        case .running(.recovering): "koe 正在检查上次保存在本机的录音，完成后会自动开始这次下载。"
        case .running(.preparing): "下载前先确认卡上清单和录音库都没有变化。录音越多，时间越长。"
        case .running(.checking): "每条录音下载前都要重新读取整张清单，可能比下载本身更久。还没有开始传输。"
        case .running(.receiving): "请让录音卡留在附近。"
        case .running(.saving): "文件已经收完，正在本机检查、登记和整理。"
        case .running(.confirming): "录音已入库。确认原件仍在卡上之后，才会继续下一条。"
        case .running(.approving): "Wi-Fi 快传前先读一遍卡上清单，确认没有变化，再请你确认是否切换网络。还没有开始传输。"
        case .running(.switching): "请按弹出的窗口操作。还没有开始传输。"
        case .running(.requesting): "热点开着时读不到卡上清单，原件要等热点关闭后统一核对。"
        case .running(.closing): "已入库的录音不受影响。关闭后会用蓝牙核对卡上原件。"
        case .running(.confirmingAll): confirmingAll(saved: saved, mayHotspotBeOpen: mayHotspotBeOpen)
        case .paused(.hotspotNotClosed) where canCloseHotspot:
            "已入库的录音不受影响。可以核对卡上原件，但热点可能还开着，核对后 koe 也不能再关闭它。要让 koe 再请录音卡关闭一次，请先点“先处理上次的网络切换”，再点“重新检查”。"
        case .paused(let problem): problem.note
        case .finished(.failed(let problem)): problem.noteBeforeStart
        case .stopping: "已入库的录音不受影响。"
        case .finished(.completed): "\(total) 条录音都在录音库中。"
        case .finished(.partial), .finished(.cancelled): summary(saved: saved, unregistered: unregistered, total: total)
        }
    }

    /// Also shown when nothing was saved, or when the card did not confirm the closing.
    private func confirmingAll(saved: Int, mayHotspotBeOpen: Bool) -> String {
        (saved > 0 ? "已入库的录音不受影响。" : "还没有录音入库。")
            + (mayHotspotBeOpen ? "koe 已不再使用热点连接，但卡热点可能还开着。" : "koe 已不再使用热点连接。")
            + (saved > 0 ? "正在用蓝牙读取清单，确认原件是否仍在卡上。" : "正在用蓝牙重新读取卡上清单。")
    }

    /// A complete file without its registration is neither in the library nor to be downloaded again.
    private func summary(saved: Int, unregistered: Int, total: Int) -> String {
        var parts = ["\(total) 条中有 \(saved) 条已在录音库中"]
        if unregistered > 0 { parts.append("另有 \(unregistered) 条已保存、待登记，不用重新下载") }
        if total > saved + unregistered { parts.append("其余没有入库") }
        return parts.joined(separator: "，") + "。"
    }

    /// Spoken by VoiceOver: the start, the end and what needs a decision. Not the steps of
    /// every recording.
    public func announcement(_ phase: DownloadPhase) -> String? {
        switch phase {
        case .running(.recovering), .running(.preparing), .paused, .finished(.completed), .finished(.failed(.connectionLost)): title(phase)
        // Not that the card is disconnected: koe may have given up waiting for that.
        case .finished: title(phase) + "。要继续下载，请重新连接录音卡。"
        case .idle, .running, .stopping: nil
        }
    }

    /// A few characters for the side bar.
    public func badge(_ phase: DownloadPhase) -> String? {
        switch phase {
        case .running: "下载中"
        case .paused: "已暂停"
        case .stopping: "正在停止"
        case .idle, .finished: nil
        }
    }

    /// Before anything is sent over Bluetooth instead. Names every recording it is about.
    public func bluetoothQuestion(_ titles: [String]) -> String {
        "将用蓝牙下载其余 \(titles.count) 条，没下载完的会从头下载。已入库的不会重传。只对这一批有效。\n\n" + titles.joined(separator: "\n")
    }

    /// Leaves a batch that has ended. After a problem the card page is where to go on.
    public func dismissButton(_ phase: DownloadPhase) -> String { phase.isProblem ? "返回录音卡" : "完成" }

    public func savedOf(_ saved: Int, total: Int) -> String { "已入库 \(saved) 条，共 \(total) 条" }

    public func remaining(_ count: Int) -> String { "还剩 \(count) 条" }

    // MARK: Bytes and time

    public func bytes(received: UInt64, target: UInt64) -> String { "已收到 \(size(received))，共 \(size(target))" }

    /// Rounded, because it is an estimate. Without one it says so.
    public func timeLeft(_ left: Duration?) -> String {
        guard let left else { return "剩余时间未知" }
        let seconds = left.components.seconds
        if seconds < 10 { return "马上就好" }
        if seconds < 60 { return "大约还要 \((seconds + 9) / 10 * 10) 秒" }
        return "大约还要 \((seconds + 59) / 60) 分钟"
    }

    // MARK: One recording

    /// The result on this Mac and the state on the card are two separate facts.
    public func status(_ item: DownloadItem) -> String {
        [result(item.result), original(item.original)].compactMap { $0 }.joined(separator: " · ")
    }

    public func result(_ result: DownloadResult) -> String {
        switch result {
        case .waiting: "等待下载"
        case .active: "正在处理"
        case .saved: "已入库"
        case .alreadySaved: "录音库中已有"
        case .savedNotRegistered: "已保存、待登记"
        case .unpublished: "已收完、待核对"
        case .failed: "没有下载完"
        case .cancelled: "已取消"
        case .skipped: "已跳过"
        }
    }

    public func original(_ original: CardOriginal) -> String? {
        switch original {
        case .notChecked: nil
        case .pending: "卡上原件待核对"
        case .present: "卡上原件仍在"
        case .absent: "卡上已找不到原录音"
        case .anomalous: "卡上原件状态异常"
        case .unknown: "卡上状态待确认"
        }
    }

    public func spoken(_ item: DownloadItem) -> String {
        ([item.title, size(item.byteCount), result(item.result)] + [original(item.original)].compactMap { $0 }).joined(separator: "，")
    }

    public func subtitle(_ item: DownloadItem) -> String { size(item.byteCount) + " · " + status(item) }

    // MARK: After an interruption

    public func interrupted(_ downloads: [InterruptedDownload], recovered: Int, failed: Bool) -> String? {
        var lines: [String] = []
        if recovered > 0 { lines.append("已补登记 \(recovered) 条上次保存好的录音。") }
        let saved = downloads.filter(\.isSaved).count, open = downloads.count - saved
        if open > 0 { lines.append("上次下载中断，有 \(open) 条没有下载完。连接录音卡后可以重新选择，会从头下载。") }
        if saved > 0 { lines.append("有 \(saved) 条已保存、待登记。文件在本机，不用重新下载。") }
        if failed { lines.append("没能检查上次的下载。请重试。") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

extension DownloadModel {
    /// What an earlier run of the app left behind.
    public var earlierText: String? { DownloadText().interrupted(interrupted, recovered: recovered, failed: recoveryFailed) }

    /// The same for VoiceOver, once it can be reached: not behind the window of `network`, nor
    /// during a batch. Only what was not read before; another failure to look counts as new.
    public func earlierAnnouncement(behind network: NetworkSwitchModel) -> Announcement? {
        guard phase == .idle, !isRecovering, !network.isPresented, let text = earlierText else { return nil }
        let new = Announcement(text: text, isImportant: recoveryFailed, number: recoveryFailed ? failedRecoveries : 0)
        return new == heardEarlier ? nil : new
    }
}

extension DownloadProblem {
    public var title: String {
        switch self {
        case .connectionLost: "和录音卡的连接断开了"
        case .libraryUnavailable: "录音库暂时不可用"
        case .libraryChanged: "录音库的记录有变化"
        case .listChanged: "卡上清单有变化"
        case .differentCard: "这不是刚才的录音卡"
        case .checkFailed: "下载前的核对没有完成"
        case .notAnswered: "录音卡没有开始传输"
        case .interrupted: "下载中断"
        case .badContent: "收到的文件有错"
        case .noSpace: "本机空间不足"
        case .notWritable: "不能写入录音文件夹"
        case .storage: "保存时出错"
        case .notPublished: "文件没有放进录音库"
        case .notRegistered: "已保存、待登记"
        case .cleanupUnfinished: "本机收尾没有完成"
        case .cannotRetry: "这次不能直接重试"
        case .originalAbsent: "卡上已找不到原录音"
        case .originalAnomalous: "卡上原件状态异常"
        case .originalUnknown: "卡上状态待确认"
        case .wifiNotUsed: "没有切换网络"
        case .wifiStopped: "还有录音没有下载"
        case .approvalExpired: "核对已过期"
        case .hotspotLost: "卡热点提前关闭"
        case .notTheCard: "对方不是录音卡"
        case .hotspotNotClosed: "不能确认卡热点已关闭"
        case .unpublished: "文件已收完、待核对"
        }
    }

    public var note: String {
        switch self {
        case .connectionLost: "还没有开始下载。请重新连接录音卡，再选择一次。"
        case .libraryUnavailable: "没有开始下载这条录音。请结束下载，在“全部录音”中查看录音库，再重新连接录音卡。"
        case .libraryChanged: "所选录音中，有的在录音库里已有记录或需要核对。请重新连接并读取清单，再选择一次。"
        case .listChanged: "没有请求后面的录音。录音卡可能录了新的录音。请结束后重新连接，读取清单，再选择一次。"
        case .differentCard: "没有请求后面的录音。请结束后连接原来的录音卡。"
        case .checkFailed: "没能重新读完卡上清单，所以没有请求这条录音。请把卡靠近 Mac 再重试，会从头下载。"
        case .notAnswered: "没有收到这条录音的内容。请把卡靠近 Mac 再重试，会从头下载。"
        case .interrupted: "这条录音没有下载完整，收到的部分不会使用。可能是连接断开、Mac 睡眠或录音卡没有回应。重试会从头下载。"
        case .badContent: "收到的内容没有通过校验，不会使用。重试会从头下载。"
        case .noSpace(let missing):
            (missing.map { "还需要 \(RecordingText().size(max($0, 1_000)))。" } ?? "") + "请清理磁盘后重试，会从头下载。已入库的录音不受影响。"
        case .notWritable: "请在访达中确认录音文件夹还在，并且可以写入，再重试。重试会从头下载。"
        case .storage: "本机没能写入这条录音，原因还不能确定。请检查磁盘后重试，会从头下载。"
        case .notPublished: "文件收完了，但没能确认保存，所以不算入库。重试会从头下载。"
        case .notRegistered: "文件已经完整保存在本机，只差登记。请重新登记，不用重新下载。以后打开 koe 时也会自动补登记。"
        case .cleanupUnfinished:
            "录音已入库，不用重新下载，但保存后的整理没有做完，可能是录音文件夹或磁盘暂时不可用。完成收尾后，才会核对卡上原件。"
        case .cannotRetry: "请结束下载，重新连接录音卡，再选择这条录音。"
        case .originalAbsent: "录音已入库，本机文件不受影响。有录音下载后不在卡上清单里，原因还不能确定。已停止后面的下载。"
        case .originalAnomalous: "录音已入库，本机文件不受影响。有录音下载后还在卡上，再次读取时却不见了。已停止后面的下载。请结束下载，再检查录音卡。"
        case .originalUnknown: "录音已入库，本机文件不受影响。没能读完卡上清单，或没能记下核对结果，所以还不能确定原件是否仍在。确认之前不会下载后面的录音。"
        case .wifiNotUsed: "这次没有开始传输，网络没有改变。可以再试一次 Wi-Fi 快传，也可以改用蓝牙。"
        case .wifiStopped: "Wi-Fi 快传已停止。已入库的录音不受影响。koe 不会自己改用蓝牙，请选择怎样下载其余录音。"
        case .approvalExpired: "这不是传输中断。从核对清单到打开热点间隔太久，卡上可能已有变化，所以没有开始传输。请重新核对，再切换一次。"
        case .hotspotLost: "录音卡自己关闭了热点，或者和它的蓝牙连接断开了。已入库的录音不受影响，没传完的部分不会使用。"
        case .notTheCard: "连上的设备没有按录音卡的方式回应，所以没有保存任何内容。请在 Wi-Fi 菜单里核对热点名称，再试一次。"
        case .hotspotNotClosed: "已入库的录音不受影响。卡热点可能还开着，koe 现在无法关闭它。请自己确认它已关闭，再核对卡上原件。"
        case .unpublished: "文件已经收完，但没能确认放进录音库，所以不算入库。它会保留在本机，koe 不会自动补上。可以跳过它，继续处理其余录音。"
        }
    }

    /// When the batch ended before its first request. There is nothing left to end or to
    /// retry, and the connection was closed.
    var noteBeforeStart: String {
        switch self {
        case .libraryUnavailable: "还没有开始下载。返回后，请先在“全部录音”中查看录音库，再重新连接录音卡。"
        case .listChanged: "还没有开始下载。录音卡可能录了新的录音。请重新连接，读取清单，再选择一次。"
        case .differentCard: "还没有开始下载。请连接原来的录音卡，再选择一次。"
        case .checkFailed: "还没有开始下载，原因还不能确定。请重新连接录音卡，读取清单，再选择一次。"
        default: note
        }
    }
}

extension DownloadAction {
    public var button: String {
        switch self {
        case .retry: "从头重试"
        case .skip: "跳过这条"
        case .end: "结束下载"
        case .register: "重新登记"
        case .finishSaving: "重试收尾"
        case .checkCard: "核对卡上原件"
        case .showFolder: "在访达中显示"
        case .useWiFi: "重新核对并用 Wi-Fi 快传"
        case .useBluetooth: "改用蓝牙下载…"
        }
    }
}

extension DownloadModel {
    /// The recording that the page is about. `nil` while it is about the whole batch.
    public var shownTitle: String? {
        switch phase {
        case .idle, .finished, .stopping, .running(.closing), .running(.confirmingAll), .paused(.hotspotNotClosed): nil
        // Before a transfer over Wi-Fi, also if the current one has failed in an earlier transfer.
        case .running(.approving), .running(.switching), .paused(.wifiNotUsed), .paused(.approvalExpired): nil
        // Every check looks at all originals, so it may be another one than was downloaded last.
        case .paused(.originalAbsent): title(.absent)
        case .paused(.originalAnomalous): title(.anomalous)
        case .paused(.originalUnknown): title(.unknown)
        case .running, .paused: currentItem?.title
        }
    }

    /// How far the batch is. `nil` before the first recording has its turn.
    public var shownCount: String? {
        switch phase {
        case .idle, .finished: nil
        case .stopping, .running(.closing), .running(.confirmingAll), .paused(.hotspotNotClosed):
            DownloadText().savedOf(savedCount, total: items.count)
        case .running, .paused: currentItem == nil ? nil : DownloadText().remaining(remainingCount)
        }
    }

    private func title(_ original: CardOriginal) -> String? {
        let found = items.filter { $0.original == original }
        guard let first = found.first else { return currentItem?.title }
        return found.count == 1 ? first.title : first.title + " 等 \(found.count) 条"
    }
}
