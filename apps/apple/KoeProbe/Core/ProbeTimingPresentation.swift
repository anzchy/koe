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
        sections = ([report.batch] + report.items).map { value in
            ProbeTimingSection(title: title(value), rateLines: [
                "接收期间：\(Self.rate(value.rates.receivingBytesPerSecond))",
                "请求至落盘：\(Self.rate(value.rates.requestToSavedBytesPerSecond))",
                "端到端：\(Self.rate(value.rates.endToEndBytesPerSecond))"
            ], countLine: "建连次数：\(Self.count(value.connectionCount))；建连失败次数：\(Self.count(value.failedConnectionCount))",
            phaseLines: ProbeTimingPhase.allCases.map { "\(Self.phase($0))：\(Self.observation(value.observation(for: $0)))" })
        }
        stageLines = report.stages.map { stage in
            let owner: String
            switch stage.scope {
            case .batch: owner = "整批／共享"
            case .item:
                owner = report.items.first(where: { $0.scope == stage.scope }).map(title) ?? "条目（序号未提供）"
            case .attempt: owner = "传输尝试（条目归属未提供）"
            }
            let duration = stage.observation == .measured ? " · \(Self.duration(stage.interval?.duration))" : ""
            let nested = stage.includesNestedStages ? " · 含嵌套阶段，不能相加" : ""
            let result: String
            if stage.observation == .measured {
                result = stage.succeeded.map { $0 ? " · 成功" : " · 失败" } ?? " · 结果未测"
            } else { result = "" }
            return "\(owner) · \(Self.phase(stage.phase))：\(Self.observation(stage.observation))\(duration)\(result)\(nested)"
        }
        var guidance = [
            "单调时钟；去重有效字节；速度单位 B/s（字节/秒），时长单位 s（秒）。",
            "接收期间：首次至末次有效字节记账；不是蓝牙空口时间。",
            "请求至落盘：已验证命令提交至隔离屏障后的已保存确认，包含校验与落盘确认。",
            "端到端：共享报告给出的条目或整批起止；整批包含正常重连和人工暂停，未剔除开销。",
            "阶段存在嵌套，不能相加作为总耗时；共享阶段仅展示一次。",
            "失败次数仅指建连失败；其他下载或留存失败查看逐条结果。缺测不代表未发生。"
        ]
        if report.stages.contains(where: { if case .attempt = $0.scope { return true }; return false }) {
            guidance.append("尝试阶段未提供条目归属映射，单列展示；每条阶段观测与速度按共享报告显示。")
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
