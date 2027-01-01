import Foundation
import KoeProtocol
import KoeSession
import KoeTransport
import KoeDownload

// Issue #90: compares the list read with whole 3 s windows with the list read that ends
// early, on one card and in one session. The values below carry only numbers and
// conclusions, never a recording, an identity or a key, so the report may be copied.

public enum ProbeListRule: Sendable {
    case fullWindows, earlyEnd
    var text: String { self == .fullWindows ? "第 1 遍，旧规则（每个请求等满 3 秒）" : "第 2 遍，新规则（收齐就结束）" }
}

public struct ProbeListPassNumbers: Equatable, Sendable {
    public var count: Int?
    public var requests = 0
    // Set once one request waited or ended early against the rule of its read.
    var againstRule = false
    // Requests that the listing allowed to end early, and whether the last one was.
    var mayEndEarly = 0
    var lastMayEndEarly = false
    // Reply frames that arrived after the reply was already complete. The last count of a
    // read is not included: nothing may end it early, so "complete" is not decided there.
    public var lateFrames = 0
    public var elapsed: Duration = .zero
}

public struct ProbeListDifferences: Equatable, Sendable {
    public let totals: Bool
    public let onlyFull: Int
    public let onlyEarly: Int
    public let times: Int
    public let sizes: Int
    // Positions that differ among the recordings present in both lists.
    public let order: Int
}

public struct ProbeListProgress: Equatable, Sendable {
    public let rule: ProbeListRule
    public let finished: Int
    public let total: Int?
    public let elapsed: Duration
    public var text: String {
        let name = rule.text
        guard let total, finished > 0, total >= finished else { return "\(name)：已完成 \(finished) 个请求。" }
        guard total > finished else { return "\(name)：已完成 \(finished)/\(total) 个请求。" }
        let minutes = (elapsed / finished * (total - finished)).probeSeconds / 60
        let rest = minutes < 1 ? "不到 1 分钟" : "约 \(Int(minutes.rounded())) 分钟"
        return "\(name)：已完成 \(finished)/\(total) 个请求。按目前速度，这一遍还需\(rest)。"
    }
}

public struct ProbeListComparison: Equatable, Sendable {
    public enum Reason: Error, Equatable, Sendable { case cancelled, sessionEnded, listChanged, readFailed, ruleNotFollowed }
    public enum Outcome: Equatable, Sendable { case identical, different(ProbeListDifferences), incomplete(Reason) }
    public let outcome: Outcome
    public let full: ProbeListPassNumbers?
    public let early: ProbeListPassNumbers?
    /// The last finished request, when the comparison ended without the numbers of its reads.
    public let stoppedAfter: ProbeListProgress?
    init(outcome: Outcome, full: ProbeListPassNumbers?, early: ProbeListPassNumbers?, stoppedAfter: ProbeListProgress? = nil) {
        self.outcome = outcome; self.full = full; self.early = early; self.stoppedAfter = stoppedAfter
    }

    static func outcome(full: ListSnapshot, early: ListSnapshot) -> Outcome {
        if full.independentCount == early.independentCount, full.entries == early.entries { return .identical }
        // A complete list never holds one name twice: strict decoding refuses it.
        var earlyByName: [String: RecordingEntry] = [:]
        for entry in early.entries { earlyByName[entry.originalName] = entry }
        let fullNames = Set(full.entries.map(\.originalName))
        var times = 0, sizes = 0, shared: [String] = []
        for entry in full.entries {
            guard let other = earlyByName[entry.originalName] else { continue }
            shared.append(entry.originalName)
            if other.recordedTime != entry.recordedTime { times += 1 }
            if other.byteCount != entry.byteCount { sizes += 1 }
        }
        let sharedEarly = early.entries.map(\.originalName).filter { fullNames.contains($0) }
        var order = 0
        for (one, other) in zip(shared, sharedEarly) where one != other { order += 1 }
        return .different(ProbeListDifferences(totals: full.independentCount != early.independentCount,
            onlyFull: full.entries.count - shared.count, onlyEarly: early.entries.count - sharedEarly.count,
            times: times, sizes: sizes, order: order))
    }

    /// Requests of one list read: a count, then a page and a count for every five recordings.
    static func requests(for count: Int) -> Int {
        count == 0 ? 2 : 1 + 2 * ((count + ReceiveLimits.maximumWindowCount - 1) / ReceiveLimits.maximumWindowCount)
    }
    public static let planText: String = {
        let examples = [100, 300, 1000].map { count -> String in
            let minutes = Double(ProbeListComparison.requests(for: count) * 3) / 60
            return "\(count) 条约 \(Int(minutes.rounded())) 分钟"
        }
        return "第 1 遍每个请求等满 3 秒，仅等待就需要：" + examples.joined(separator: "，")
            + "。每个请求还要重新连接和认证，第 2 遍另计，所以实际更久。开始后会按实测速度显示剩余时间。"
    }()

    /// Only identical lists without a late frame lead on. Everything else stops here.
    public var mayGoOn: Bool { outcome == .identical && full?.lateFrames == 0 }
    public var headline: String {
        switch outcome {
        case .identical where mayGoOn: "结论：一致。两遍的文件名、录制时间、大小、顺序和总数都相同。"
        case .identical: "结论：清单一致，但收齐之后仍有内容到达。先不要下载。"
        case .different: "结论：不一致。不要下载。"
        case .incomplete: "结论：没有完成，不能当作一致。不要下载。"
        }
    }
    /// For the status line of the window, next to the conclusion.
    public var nextStep: String {
        switch outcome {
        case .identical where mayGoOn: "清单对比已结束，两遍一致。对比用的清单不能用来下载；如需下载，须另行读取完整清单。"
        case .identical: "清单对比已结束：清单一致，但收齐之后仍有内容到达。先不要下载，复制报告并记入 #90，由仓库所有者决定。"
        case .different: "清单对比已结束：两遍不一致。不要下载。"
        case .incomplete: "清单对比没有完成。不要下载。"
        }
    }
    public var details: [String] {
        var lines: [String] = []
        switch outcome {
        case .identical:
            if !mayGoOn { lines.append("请复制报告并记入 #90，由仓库所有者决定是否继续。") }
        case .different(let value):
            if value.totals { lines.append("总数：旧规则 \(Self.number(full?.count)) 条，新规则 \(Self.number(early?.count)) 条。") }
            if value.onlyFull + value.onlyEarly > 0 {
                lines.append("文件名：\(value.onlyFull) 条只在旧规则中出现，\(value.onlyEarly) 条只在新规则中出现。")
            }
            if value.times > 0 { lines.append("录制时间：\(value.times) 条不同。") }
            if value.sizes > 0 { lines.append("大小：\(value.sizes) 条不同。") }
            if value.order > 0 { lines.append("顺序：\(value.order) 个位置不同。") }
            lines.append("读取期间有新录音也会造成不一致。确认录音卡已停录后，可以重新对比一次。")
        case .incomplete(let reason):
            lines.append("原因：" + Self.text(reason))
            if let last = stoppedAfter { lines.append("最后完成的请求：\(last.rule.text)，第 \(last.finished) 个。") }
            else if full == nil { lines.append("停止前没有完成任何请求。") }
        }
        if let full { lines.append(Self.text("旧规则", full)) }
        if let early { lines.append(Self.text("新规则", early)) }
        if let full {
            lines.append("旧规则那一遍，回复收齐之后又到 \(full.lateFrames) 帧。不含最后一次总数核对、录音卡主动发送的状态通知和读取失败的请求。")
        }
        return lines
    }
    public var reportText: String { (["KoeProbe 清单读法对比（#90）", headline] + details).joined(separator: "\n") }

    private static func number(_ value: Int?) -> String { value.map(String.init) ?? "未知" }
    private static func text(_ name: String, _ value: ProbeListPassNumbers) -> String {
        let seconds = String(format: "%.1f", value.elapsed.probeSeconds)
        return "\(name)：\(number(value.count)) 条，\(value.requests) 个请求，用时 \(seconds) 秒（含重新连接和认证）。"
    }
    private static func text(_ reason: Reason) -> String {
        switch reason {
        case .cancelled: "已取消。"
        case .sessionEnded: "连接中断、设备身份没有通过核对，或录音卡发来了错误内容。"
        case .listChanged: "读取期间总数或剩余空间变了，可能有新录音。"
        case .readFailed: "有一遍清单没有读全，或内容互相矛盾。"
        case .ruleNotFollowed: "有一遍没有按规定的方式等待，结果不能用来对比。"
        }
    }
}

extension Duration {
    var probeSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

// One of the two reads. It is current only inside the task that runs the read, so the old
// rule cannot reach any other read, and it disappears with the task on every exit.
actor ProbeListPass {
    @TaskLocal static var current: ProbeListPass?
    nonisolated let rule: ProbeListRule
    private let clock: any DownloadClock
    private let began: Duration
    private let progress: @Sendable (ProbeListProgress) async -> Void
    private var numbers = ProbeListPassNumbers()
    init(rule: ProbeListRule, clock: any DownloadClock, began: Duration, progress: @escaping @Sendable (ProbeListProgress) async -> Void) {
        self.rule = rule; self.clock = clock; self.began = began; self.progress = progress
    }
    // `mayEnd`: the listing allowed this request to end early.
    fileprivate func finished(_ command: UInt16, _ reply: BluetoothWindowReply, mayEnd: Bool, completeAt: Int?) async {
        numbers.requests += 1
        if reply.endedEarly != (mayEnd && rule == .earlyEnd) { numbers.againstRule = true }
        if mayEnd { numbers.mayEndEarly += 1 }
        numbers.lastMayEndEarly = mayEnd
        if let completeAt { numbers.lateFrames += reply.replies.count - completeAt }
        if numbers.count == nil, command == 0x42 { numbers.count = Self.count(reply.replies) }
        let finished = numbers.requests, total = numbers.count.map { ProbeListComparison.requests(for: $0) }
        await progress(ProbeListProgress(rule: rule, finished: finished, total: total, elapsed: await clock.elapsed() - began))
    }
    func result() async -> ProbeListPassNumbers {
        var value = numbers
        value.elapsed = await clock.elapsed() - began
        return value
    }
    // For the expected time and the report only. The list itself is checked by KoeKit.
    private static func count(_ replies: [Data]) -> Int? {
        var decoder = FrameDecoder()
        guard let reply = replies.first, let frame = try? decoder.append(reply).first, frame.body.count == 12 else { return nil }
        var value = 0
        for (offset, byte) in frame.body.prefix(4).enumerated() { value |= Int(byte) << (offset * 8) }
        return value <= ReceiveLimits.maximumListCount ? value : nil
    }
}
extension ProbeListPassNumbers {
    // A read with one request that did not wait, or did not end early, as its rule says
    // proves nothing. Every request but the last must have been allowed to end early: if none
    // was, both reads would wait and agree without ever comparing the two rules.
    func followedRule(count: Int) -> Bool {
        let expected = ProbeListComparison.requests(for: count)
        return !againstRule && requests == expected && mayEndEarly == expected - 1 && !lastMayEndEarly
    }
}

// Passes everything through. Only a connection opened inside a comparison is observed;
// every other connection, also each one used for a download, is the radio's own.
struct ProbeComparisonRadio: BluetoothRadio {
    let radio: any BluetoothRadio
    func availability() async -> BluetoothAvailability { await radio.availability() }
    func waitForAuthorization() async throws -> BluetoothAvailability { try await radio.waitForAuthorization() }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        try await radio.scan(generation: generation, report: report)
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        let connection = try await radio.connect(id: id, generation: generation)
        guard let pass = ProbeListPass.current else { return connection }
        return ObservedListConnection(connection: connection, pass: pass)
    }
    func connectionDiagnostic(for generation: UUID) async -> BluetoothConnectionDiagnostic? {
        await radio.connectionDiagnostic(for: generation)
    }
}

// Has no download or hotspot of its own: the protocol's defaults refuse both.
private struct ObservedListConnection: BluetoothConnection {
    let connection: any BluetoothConnection
    let pass: ProbeListPass
    var generation: UUID { connection.generation }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome { try await connection.writeAuthentication(bytes) }
    func readAuthentication() async throws -> BluetoothPacket { try await connection.readAuthentication() }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try await readOnlyWindow(command: command, body: body, until: nil).replies
    }
    func readOnlyWindow(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply {
        let mark = CompletionMark(), mayEnd = pass.rule == .earlyEnd
        var check: BluetoothWindowCheck?
        if let isComplete {
            // The old rule asks the same question but never ends the window on the answer.
            check = { replies in
                let complete = mark.reached(replies.count) { isComplete(replies) }
                return complete && mayEnd
            }
        }
        let reply = try await connection.readOnlyWindow(command: command, body: body, until: check)
        await pass.finished(command, reply, mayEnd: isComplete != nil, completeAt: mark.value)
        return reply
    }
    func notices() async -> AsyncStream<BluetoothNotice> { await connection.notices() }
    func close() async { await connection.close() }
}

// Number of reply frames when the reply was first complete. Set on the transport's queue.
private final class CompletionMark: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: Int?
    var value: Int? { lock.withLock { frames } }
    func reached(_ count: Int, _ isComplete: () -> Bool) -> Bool {
        lock.withLock {
            if frames == nil, isComplete() { frames = count }
            return frames != nil
        }
    }
}

public protocol ProbeListComparing: Sendable {
    /// Reads the list twice, first with whole windows. Throws only if it could not start.
    func compareListing(progress: @escaping @Sendable (ProbeListProgress) async -> Void) async throws -> ProbeListComparison
}
