import SwiftUI
import KoeProbeCore
import KoeSession
import KoeTransport

@MainActor @Observable final class ProbeModel {
    var status = "未连接；不会自动扫描或连接。"
    var candidates: [AdvertisedCard] = []
    var selected: UUID?
    var deviceKey = ""
    var transportKey = ""
    var confirmed = false
    var busy = false
    var ready = false
    var rows: [String] = []
    var summary = "尚未读取；列清单不构成下载授权。存储尾字段含义未知。"
    private let runtime: ProbeRuntime?
    private var observation: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    init() {
        runtime = try? ProbeRuntime(radio: CoreBluetoothRadio())
        if runtime == nil { status = "初始化失败；未访问蓝牙。" }
    }
    func observe() async {
        guard let runtime else { return }
        let stream = await runtime.sessions.states()
        observation = Task { [weak self] in
            for await state in stream {
                guard !Task.isCancelled else { break }
                switch state {
                case .waitingForPermission: self?.status = "等待系统蓝牙授权；等待不计入扫描时限。"
                case .scanning(let attempt): self?.status = "只读扫描 \(attempt)/2（每窗 15 秒）"
                case .connecting(let attempt): self?.status = "连接 \(attempt)/3"
                case .authenticating: self?.status = "正在正常认证及核对固件、设备身份"
                case .ready: self?.status = "会话已就绪（固件 0.2.5 已核对）"
                case .failed(let issue): self?.ready = false; self?.rows = []; self?.status = Self.message(issue)
                case .disconnected: self?.ready = false; self?.rows = []; self?.status = "已断开"
                default: break
                }
            }
        }
    }
    static func message(_ issue: ConnectionIssue) -> String {
        switch issue {
        case .permissionDenied: "蓝牙权限未允许"
        case .bluetoothOff: "蓝牙已关闭"
        case .scanTimeout: "扫描初始化超时；未据此认定无设备"
        case .noDevice: "完整扫描窗内未发现候选"
        case .missingCredential, .invalidCredential: "需要本次显式配置的有效凭证"
        case .authenticationRejected: "认证被拒绝；不自动重试"
        case .ambiguousCandidates: "有多个候选；请明确选择"
        default: "会话失败或证据不符；已停止。请断开后重新读取。"
        }
    }
    func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }; busy = true
        self.operation = Task { defer { busy = false }; do { try await operation() }
            catch let issue as ConnectionIssue { status = Self.message(issue) }
            catch { status = "只读操作未通过；清单不得视为完整。请断开后重新读取。"; ready = false }
        }
    }
    func scan() { run { [self] in
        guard confirmed, let runtime else { return }
        ready = false; rows = []; candidates = []; selected = nil
        candidates = try await runtime.discover()
        if candidates.count == 1 { selected = candidates.first?.id }
        status = "发现 \(candidates.count) 个候选；待用户选择和连接。"
    } }
    func connect() { run { [self] in
        guard confirmed, let runtime, let selected else { return }
        defer { deviceKey = ""; transportKey = "" }
        try await runtime.connect(selected, device: deviceKey, transport: transportKey)
        ready = true
    } }
    func list() { run { [self] in
        guard ready, let runtime else { return }; rows = []
        let result = try await runtime.refresh(), snapshot = result.snapshot
        rows = snapshot.entries.enumerated().map { index, entry in
            "S\(String(format: "%03d", index + 1))   \(entry.recordedTime)   \(entry.byteCount) B"
        }
        let total = snapshot.independentCount.map(String.init) ?? "未知"
        let windows = snapshot.coveredRanges.map { "\($0.lowerBound)–\($0.upperBound)" }.joined(separator: ", ")
        summary = "设备独立计数 \(total)，严格解析 \(snapshot.entries.count) 条；覆盖 [\(windows)]。\(result.isDownloadReady ? "当次清单完整。" : "部分或未知，未通过完整性核对。")存储尾字段含义未知；无下载授权。"
        status = result.isDownloadReady ? "只读清单核对通过；真卡验收还需人工记录。" : "已停止；清单未通过完整性核对。"
    } }
    func cancel() async {
        let previous = operation
        previous?.cancel()
        await runtime?.disconnect()
        await previous?.value
        operation = nil; busy = false
        candidates = []; selected = nil; ready = false; rows = []
        deviceKey = ""; transportKey = ""; summary = "已断开；先前清单不可沿用。"
        status = "已断开"
    }
}

@main struct KoeProbeApp: App {
    @State private var model = ProbeModel()
    var body: some Scene {
        WindowGroup("KoeProbe · 只读清单") {
            VStack(alignment: .leading, spacing: 12) {
                Text("GetSeed Mac 只读验证").font(.title2)
                Text("仅搜索、认证及列清单。不会对时、下载、删除、升级或上传。")
                Toggle("我已确认本人设备可用，手机官方 App 已断开", isOn: $model.confirmed)
                HStack {
                    Button("开始只读扫描", action: model.scan).disabled(!model.confirmed || model.busy || model.ready)
                    Picker("候选", selection: $model.selected) {
                        Text("请选择").tag(UUID?.none)
                        ForEach(Array(model.candidates.enumerated()), id: \.element.id) { index, card in
                            Text("候选 \(index + 1)").tag(Optional(card.id))
                        }
                    }
                }
                SecureField("本次设备凭证（32 个十六进制字符）", text: $model.deviceKey)
                SecureField("本次传输层配置（32 个十六进制字符）", text: $model.transportKey)
                Text("仅进程内使用，不读取 .env 或旧客户端，不写入磁盘或日志。关闭/断开后需重新提供。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("连接所选设备", action: model.connect).disabled(model.busy || model.selected == nil || model.ready || !model.confirmed)
                    Button("读取完整清单", action: model.list).disabled(model.busy || !model.ready)
                    Button("断开 / 取消") { Task { await modelCancel() } }
                }
                Text(model.status).accessibilityIdentifier("probeStatus")
                Text(model.summary).font(.callout)
                List(model.rows, id: \.self) { Text($0).monospaced() }
            }.padding(20).frame(minWidth: 680, minHeight: 480).task { await model.observe() }
        }
    }
    @MainActor private func modelCancel() async { await model.cancel() }
}
