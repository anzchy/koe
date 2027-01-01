import KoeProtocol

/// What is going on with the list: one sentence, and the step that helps.
public struct CardListMessage: Equatable, Sendable {
    public enum Action: Sendable { case readAgain, checkLibrary }
    public let title: String
    public let note: String
    public var action: Action?
    public var isProblem = false
    public var isBusy = false

    public var button: String? {
        switch action {
        case .readAgain: "重新读取清单"
        case .checkLibrary: "重试"
        case nil: nil
        }
    }
}

extension CardListProblem {
    public var title: String {
        switch self {
        case .incomplete: "清单没有读完整"
        case .timeout: "读取清单超时"
        case .changed: "读取时清单有变化"
        case .tooMany: "卡上的录音太多"
        case .interrupted: "清单读取中断"
        }
    }

    public var note: String {
        switch self {
        case .incomplete: "读到的内容和录音卡报告的总数对不上，所以暂时不能选择。请重新读取。"
        case .timeout: "录音卡没有及时回应，所以暂时不能选择。请把卡靠近 Mac，再重新读取。"
        case .changed: "录音卡可能正在录音。请等录音结束，再重新读取。"
        case .tooMany: "koe 一次最多能读取 \(ReceiveLimits.maximumListCount) 条，所以不能选择。录音都还在卡上。"
        case .interrupted: "和录音卡的连接没有保持住。请重新读取；如果不行，请断开后再连接。"
        }
    }
}

extension CardRecording {
    public var title: String { RecordingText().title(shown) }
}

extension CardListModel {
    /// `nil` when the list is complete and the library has answered.
    public var message: CardListMessage? {
        switch state {
        case .unread: return nil
        case .reading: return CardListMessage(title: "正在读取清单", note: "录音越多，时间越长。请让录音卡留在附近，读取时不要断开。", isBusy: true)
        case .failed(let problem):
            let part = recordings.isEmpty ? "" : "现在列出的 \(recordings.count) 条只是一部分。"
            return CardListMessage(title: problem.title, note: problem.note + part, action: .readAgain, isProblem: true)
        case .complete:
            if recordings.isEmpty {
                return CardListMessage(title: "卡上没有录音", note: "录音卡报告的录音总数是 0。录好以后，可以重新读取。", action: .readAgain)
            }
        }
        switch library {
        case .unknown, .known: return nil
        case .checking: return CardListMessage(title: "正在核对录音库", note: "核对完才知道哪些录音已经下载。", isBusy: true)
        case .failed(let problem):
            return CardListMessage(title: "录音库暂时不可用", note: "\(problem.title)。现在不能确定哪些录音已经下载，所以暂时不能选择。",
                                   action: .checkLibrary, isProblem: true)
        }
    }

    public func perform(_ action: CardListMessage.Action) {
        switch action {
        case .readAgain: refresh()
        case .checkLibrary: checkLibrary()
        }
    }

    public var summary: String {
        "卡上有 \(recordings.count) 条录音，" + (availableCount == 0 ? "没有可以下载的。" : "可以下载 \(availableCount) 条。")
    }

    public var selectionText: String {
        guard let choice else { return "没有选择录音" }
        return "已选 \(choice.count) 条 · \(RecordingText().size(Int64(clamping: choice.byteCount)))"
    }

    // MARK: One recording

    /// In the same unit as the sizes in the list.
    private static let limit = RecordingText().size(Int64(clamping: ReceiveLimits.maximumFileBytes))

    /// The download state, or why there is none. `nil` while the card is read.
    public func status(of recording: CardRecording) -> String? {
        if recording.isTooLarge { return "超过大小上限，不能下载" }
        switch recording.copy {
        case .notDownloaded: return "未下载"
        case .inLibrary: return "已在录音库中"
        case .fileMissing: return "本机文件缺失"
        case .needsCheck: return "待重验"
        case .unsettled: return "待核对"
        case .interrupted: return "上次没有下载完"
        case nil: break
        }
        switch library {
        case .checking: return "正在核对"
        case .failed: return "下载状态未知"
        case .unknown, .known: return nil
        }
    }

    public func subtitle(of recording: CardRecording) -> String {
        let doubt = recording.clockDoubt == nil ? nil : "时间可能不准"
        return [RecordingText().size(recording.shown.byteCount), status(of: recording), doubt].compactMap { $0 }.joined(separator: " · ")
    }

    /// One sentence for VoiceOver, instead of separate pieces of a row.
    public func spoken(_ recording: CardRecording) -> String {
        let doubt = recording.clockDoubt == nil ? nil : "时间可能不准"
        return [RecordingText().spoken(recording.shown), status(of: recording), doubt].compactMap { $0 }.joined(separator: "，")
    }

    /// Says what the less common states in this list mean.
    public var explanations: [String] {
        var lines: [String] = []
        func explain(_ text: String, _ matches: (CardRecording) -> Bool) {
            let count = recordings.filter(matches).count
            if count > 0 { lines.append("有 \(count) 条" + text) }
        }
        explain("超过大小上限 \(Self.limit)。koe 还不能下载这么大的录音，它们仍在卡上。") { $0.isTooLarge }
        explain("待核对：上次下载的结果还没有确认，本机可能已有完整文件。请先不要重复下载。") { $0.copy == .unsettled }
        explain("待重验：本机文件和保存时不一样。请先在录音库中查看，不用重新下载。") { $0.copy == .needsCheck }
        // Nothing is offered that the list does not allow now.
        explain("上次没有下载完。" + (canSelect ? "可以重新选择，会从头下载。" : "")) { $0.copy == .interrupted }
        explain("的本机文件缺失。可以把文件放回录音文件夹" + (canSelect ? "，也可以选择重新下载。" : "。")) { $0.copy == .fileMissing }
        explain("的录制时间晚于这台 Mac 的当前时间。录音卡的时钟或时区可能不对，koe 不会改动时间。") { $0.clockDoubt == .ahead }
        explain("的录制时间早于 \(ClockDoubt.earliestYear) 年。录音卡的时钟可能没有设置过，koe 不会改动时间。") { $0.clockDoubt == .tooEarly }
        return lines
    }
}
