import Foundation

public struct ProbeTimingSection: Equatable, Sendable {
    public let title: String
    public let rateLines: [String]
    public let countLine: String
    public let phaseLines: [String]
}

// Display-only whitelist: no source/copy metadata, raw errors, UUID strings,
// timing collection, or local throughput/phase aggregation.
public struct ProbeTimingPresentation: Equatable, Sendable {
    public let sections: [ProbeTimingSection]
    public let stageLines: [String]
    public let notes: [String]
    public let state: String
    public init(report: ProbeTimingReport) {
        func title(_ value: ProbeTimingScopeReport) -> String {
            if case .batch = value.scope { return "整批" }
            return value.ordinal.flatMap { $0 > 0 ? "条目 \($0)" : nil } ?? "条目（序号未提供）"
        }
        let provisional: Bool
        switch report.batchState {
        case .idle, .running, .paused: provisional = true
        default: provisional = false
        }
        sections = ([report.batch] + report.items).map { value in
            // A paused snapshot retains its last observation for compatibility;
            // that is not a completed batch denominator. Do not recompute it.
            let batchEndRate = value.scope == .batch && provisional ? nil : value.rates.endToEndBytesPerSecond
            return ProbeTimingSection(title: title(value), rateLines: [
                "接收期间：\(Self.rate(value.rates.receivingBytesPerSecond))",
                "请求至落盘：\(Self.rate(value.rates.requestToSavedBytesPerSecond))",
                "端到端：\(Self.rate(batchEndRate))"
            ], countLine: "建连次数：\(Self.count(value.connectionCount))；建连失败次数：\(Self.count(value.failedConnectionCount))",
            phaseLines: ProbeTimingPhase.allCases.map { "\(Self.phase($0))：\(Self.observation(value.observation(for: $0)))" })
        }
        let walls = report.stages.filter { $0.scope == .batch && $0.phase == .batchEndToEnd && $0.observation == .measured }.compactMap(\.interval)
        let wall = !provisional && walls.count == 1 ? walls.first : nil
        func period(_ stage: ProbeTimingStageReport) -> String {
            guard let wall, let interval = stage.interval else { return "时段归属未测" }
            if stage.scope == .batch && stage.phase == .batchEndToEnd { return "批内墙钟" }
            if interval.ended <= wall.began && interval.began < wall.began { return "批前准备" }
            if interval.began >= wall.began && interval.ended <= wall.ended { return "批内" }
            if stage.phase == .manualPause && interval.began >= wall.ended { return "批后人工确认（不计入批内）" }
            return "跨墙钟边界，独立展示"
        }
        stageLines = report.stages.map { stage in
            let owner: String
            switch stage.scope {
            case .batch: owner = "整批／共享"
            case .item:
                owner = report.items.first(where: { $0.scope == stage.scope }).map(title) ?? "条目（序号未提供）"
            case .attempt(let attempt):
                if let item = report.attemptItems[attempt],
                   let value = report.items.first(where: { $0.scope == .item(item) }),
                   let ordinal = value.ordinal, ordinal > 0 {
                    owner = "条目 \(ordinal) · 传输尝试"
                } else { owner = "传输尝试（条目归属未提供）" }
            }
            let duration = stage.observation == .measured ? " · \(Self.duration(stage.interval?.duration))" : ""
            let nested = stage.includesNestedStages ? " · 含嵌套阶段，不能相加" : ""
            let result: String
            if stage.observation == .measured {
                result = stage.succeeded.map { $0 ? " · 成功" : " · 失败" } ?? " · 结果未测"
            } else { result = "" }
            return "\(owner) · \(period(stage)) · \(Self.phase(stage.phase))：\(Self.observation(stage.observation))\(duration)\(result)\(nested)"
        }
        var guidance = [
            "单调时钟；去重有效字节；速度单位 B/s（字节/秒），时长单位 s（秒）。",
            "接收期间：按共享报告的成功保存传输汇总首次至末次有效字节记账；不是蓝牙空口时间。",
            "请求至落盘：按共享报告的成功保存传输汇总已验证命令提交至隔离屏障后的已保存确认，包含校验与落盘确认；失败尝试原记录单独保留。",
            "端到端：共享报告给出的条目或整批起止；批内包含此前人工暂停和正常重连，完成以末条计划留存复查结束为准，全部跳过等情况以处理结束为准。前置准备不加入批内速度分母。",
            "取消以安全收尾结束为终点。末条留存通过后的人工继续确认单列，不延长批内墙钟；暂停期间尚无权威终态区间。",
            "阶段存在嵌套，不能相加作为总耗时；共享阶段仅展示一次。",
            "失败次数仅指建连失败；其他下载或留存失败查看逐条结果。缺测不代表未发生。",
            "接收期间和请求至落盘两种汇总速率仅统计经校验落盘的成功尝试；失败尝试的字节与耗时仍保留在原始记录，不计入成功汇总。"
        ]
        if provisional {
            guidance.append("暂停或执行中的批次仅有临时观测；整批端到端速率待终态墙钟确认，不作为已完成基准。")
        }
        if let wall {
            guidance.append("批内墙钟区间：\(Self.duration(wall.began)) → \(Self.duration(wall.ended))（单调时间轴）；准备阶段独立展示，不相加。")
        } else { guidance.append("批内墙钟边界未测；阶段时段归属未测，不推算批次分母。") }
        if report.stages.contains(where: { stage in
            guard case .attempt(let attempt) = stage.scope else { return false }
            guard let item = report.attemptItems[attempt], let ordinal = report.items.first(where: { $0.scope == .item(item) })?.ordinal else { return true }
            return ordinal <= 0
        }) {
            guidance.append("部分尝试阶段缺少映射或序号，条目归属未测；不按数组位置、传输标识或当前项推断。")
        }
        if !report.issues.isEmpty { guidance.append("计时报告存在冲突或非法区间；受影响数值未测或不可计算。") }
        notes = guidance
        switch report.batchState {
        case nil: state = "批次状态未测"
        case .idle: state = "尚未开始"
        case .running: state = "正在执行；测量尚可能不完整"
        case .paused: state = "已暂停；保留失败与重试历史"
        case .completed: state = "本批次已完成"
        case .partial: state = "部分完成"
        case .cancelled: state = "已取消；保留已测数据"
        }
    }
    public var lines: [String] {
        [state] + notes + sections.flatMap { [$0.title] + $0.rateLines + [$0.countLine] + $0.phaseLines } + stageLines
    }
    public static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "未测或不可计算" }
        if value < 0.01 { return "<0.01 B/s" }
        return String(format: "%.2f B/s", locale: Locale(identifier: "en_US_POSIX"), value)
    }
    public static func duration(_ value: Duration?) -> String {
        guard let value, value >= .zero else { return "未测或不可计算" }
        let parts = value.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        guard seconds.isFinite, seconds >= 0 else { return "未测或不可计算" }
        if seconds > 0 && seconds < 0.001 { return "<0.001 s" }
        return String(format: "%.3f s", locale: Locale(identifier: "en_US_POSIX"), seconds)
    }
    private static func count(_ value: Int?) -> String {
        guard let value, value >= 0 else { return "未测" }; return "\(value) 次"
    }
    private static func observation(_ value: ProbeTimingObservation) -> String {
        switch value {
        case .measured: "已测（measured）"
        case .notOccurred: "未发生（notOccurred）"
        case .notMeasured: "未测（notMeasured）"
        }
    }
    private static func phase(_ value: ProbeTimingPhase) -> String {
        switch value {
        case .queued: "排队"
        case .discovery: "发现"
        case .authorizationWait: "系统授权等待"
        case .connection: "建连"
        case .authentication: "认证"
        case .listRead: "清单读取"
        case .firstByteWait: "首字节等待"
        case .receiving: "数据接收"
        case .validationAndSave: "校验落盘"
        case .retentionReview: "留存复查"
        case .reconnect: "重连"
        case .requestToSaved: "请求至落盘"
        case .batchEndToEnd: "整批端到端"
        case .manualPause: "人工暂停"
        case .itemEndToEnd: "单条端到端"
        }
    }
}
