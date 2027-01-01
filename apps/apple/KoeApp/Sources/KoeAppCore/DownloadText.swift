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
        case .paused(let problem): problem.title
        case .stopping: "正在停止下载"
        case .finished(.completed): "下载完成"
        case .finished(.partial): "下载已结束"
        case .finished(.cancelled): "已取消下载"
        case .finished(.failed(let problem)): problem.title
        }
    }

    public func note(_ phase: DownloadPhase, saved: Int, unregistered: Int, total: Int) -> String {
        switch phase {
        case .idle: ""
        case .running(.recovering): "koe 正在检查上次保存在本机的录音，完成后会自动开始这次下载。"
        case .running(.preparing): "下载前先确认卡上清单和录音库都没有变化。录音越多，时间越长。"
        case .running(.checking): "每条录音下载前都要重新读取整张清单，可能比下载本身更久。还没有开始传输。"
        case .running(.receiving): "请让录音卡留在附近。"
        case .running(.saving): "文件已经收完，正在本机检查、登记和整理。"
        case .running(.confirming): "录音已入库。确认原件仍在卡上之后，才会继续下一条。"
        case .paused(let problem): problem.note
        case .finished(.failed(let problem)): problem.noteBeforeStart
        case .stopping: "已入库的录音不受影响。"
        case .finished(.completed): "\(total) 条录音都在录音库中。"
        case .finished(.partial), .finished(.cancelled): summary(saved: saved, unregistered: unregistered, total: total)
        }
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
        case .running(.recovering), .running(.preparing), .paused, .finished: title(phase)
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
        case .failed: "没有下载完"
        case .cancelled: "已取消"
        case .skipped: "已跳过"
        }
    }

    public func original(_ original: CardOriginal) -> String? {
        switch original {
        case .notChecked: nil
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
        }
    }

    public var note: String {
        switch self {
        case .connectionLost: "还没有开始下载。请重新连接录音卡，再选择一次。"
        case .libraryUnavailable: "没有开始下载这条录音。请先在“全部录音”中查看录音库，再重新连接录音卡。"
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
        case .originalAnomalous: "录音已入库，本机文件不受影响。有录音下载后还在卡上，再次读取时却不见了。已停止后面的下载，请先检查录音卡。"
        case .originalUnknown: "录音已入库，本机文件不受影响。没能读完卡上清单，或没能记下核对结果，所以还不能确定原件是否仍在。确认之前不会下载后面的录音。"
        }
    }

    /// When the batch ended before its first request. There is nothing left to end or to
    /// retry, and the connection was closed.
    var noteBeforeStart: String {
        switch self {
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
        case .checkCard: "再核对一次"
        case .showFolder: "在访达中显示"
        }
    }
}
