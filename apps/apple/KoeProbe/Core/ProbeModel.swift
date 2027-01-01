import Foundation
import Observation
import KoeSession

public protocol ProbeModelRuntime: Sendable {
    func states() async -> AsyncStream<ConnectionStatus>
    func currentSession() async throws -> SessionContext
    func verify(_ session: SessionContext) async throws
    func discover() async throws -> [AdvertisedCard]
    func connect(_ id: UUID, device: String, transport: String) async throws
    func refresh() async throws -> ListingReadResult
    func disconnect() async
    func readFailureDiagnostic() async -> ProbeReadFailureDiagnostic?
}
public extension ProbeModelRuntime {
    func readFailureDiagnostic() async -> ProbeReadFailureDiagnostic? { nil }
}
extension ProbeRuntime: ProbeModelRuntime {
    public func states() async -> AsyncStream<ConnectionStatus> { await sessions.states() }
    public func currentSession() async throws -> SessionContext { try await sessions.currentSession() }
    public func verify(_ session: SessionContext) async throws { try await sessions.verify(session) }
}

@MainActor @Observable public final class ProbeModel {
    public let download: ProbeNativeDownloadModel
    public private(set) var status = "未连接；不会自动扫描或连接。"
    public private(set) var candidates: [AdvertisedCard] = []
    public var selected: UUID?
    public var deviceKey = ""
    public var transportKey = ""
    public var confirmed = false
    public private(set) var busy = false
    public private(set) var ready = false
    public private(set) var rows: [String] = []
    public private(set) var summary = "尚未读取；列清单不构成下载授权。存储尾字段含义未知。"
    // Numbers and a conclusion only. Kept after a disconnect so that it can be copied, and
    // cleared before another scan, connection or comparison.
    public private(set) var comparison: ProbeListComparison?
    private var comparisonStep: ProbeListProgress?
    public var comparisonProgress: String? { comparisonStep?.text }
    private enum Kind { case scan, connect, list, compare, cancel }
    private enum ReadDiagnosticDelivery: String {
        case pendingSnapshot = "pending_snapshot", pendingDrain = "pending_drain"
        case refreshingSnapshot = "refreshing_snapshot", snapshotMissing = "snapshot_missing", complete
    }
    private struct Operation {
        let id = UUID()
        let revision: UInt64
        let kind: Kind
        let session: SessionContext?
    }
    private let runtime: (any ProbeModelRuntime)?
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var cancellation: Task<Void, Never>?
    @ObservationIgnored private var readFailureDelivery: Task<Void, Never>?
    private var readRevision: UInt64?
    private var active: Operation?
    private var revision: UInt64 = 0
    private var lease: SessionContext?
    public init(runtime: (any ProbeModelRuntime)?) {
        self.runtime = runtime
        download = ProbeNativeDownloadModel(runtime: runtime as? any ProbeNativeDownloadRunning)
        download.onStartupFailure = { [weak self] in
            self?.endSession("下载启动未成功；旧会话及清单已失效，请重新只读连卡。")
        }
        if runtime == nil { status = "初始化失败；未访问蓝牙。" }
    }
    deinit { observation?.cancel(); operation?.cancel(); cancellation?.cancel(); readFailureDelivery?.cancel() }
    func waitForOperation() async { await operation?.value }
    func waitForReadFailureDiagnostic() async { await readFailureDelivery?.value }
    private func clearReadOnlyProjection() {
        rows = []; summary = "当前清单未确认；先前结果不可沿用。存储尾字段含义未知；无下载授权。"
    }
    private func clearClaim() {
        download.invalidateView()
        clearReadOnlyProjection()
    }
    private func clearDiscoverySelection() {
        candidates = []; selected = nil
    }
    private func clearInputsAndSelection() {
        deviceKey = ""; transportKey = ""; clearDiscoverySelection()
    }
    private func settleComparison(_ value: ProbeListComparison) { comparison = value; comparisonStep = nil }
    // A comparison that loses its session or is cancelled must never look finished.
    private func abandonComparison(_ reason: ProbeListComparison.Reason) {
        guard active?.kind == .compare else { return }
        settleComparison(ProbeListComparison(outcome: .incomplete(reason), full: nil, early: nil, stoppedAfter: comparisonStep))
    }
    private func endSession(_ message: String) {
        abandonComparison(.sessionEnded)
        lease = nil; ready = false; clearDiscoverySelection(); clearClaim(); status = message
        // A terminal session event does not prove that disconnect and the
        // previous operation have drained. Only the cancel owner releases busy.
        guard active?.kind != .cancel else { return }
        revision &+= 1; active = nil; operation?.cancel()
        busy = false
    }
    private func accepts(_ token: Operation) -> Bool { active?.id == token.id && revision == token.revision }
    private func acceptsReadDiagnostic(_ terminalRevision: UInt64) -> Bool {
        revision == terminalRevision && active == nil && !ready
    }
    private func presentReadDiagnostic(_ diagnostic: ProbeReadFailureDiagnostic?, delivery: ReadDiagnosticDelivery, message: String) {
        status = message + " read_diagnostic=" + delivery.rawValue
        if let diagnostic { status += " " + diagnostic.statusText }
    }
    private func begin(_ kind: Kind) -> Operation {
        if kind == .cancel { abandonComparison(.cancelled) }
        else if kind != .list { comparison = nil; comparisonStep = nil }
        revision &+= 1
        let reads = kind == .list || kind == .compare
        let token = Operation(revision: revision, kind: kind, session: reads ? lease : nil)
        readRevision = reads ? revision : nil
        active = token; busy = true; clearClaim()
        switch kind {
        case .scan: lease = nil; ready = false; clearDiscoverySelection(); status = "正在开始只读扫描；当次清单未确认。"
        case .connect: lease = nil; ready = false; status = "正在连接所选设备；当次清单未确认。"
        case .list: status = "正在读取并核对当次清单。"
        case .compare: status = "正在用两种读法各读一遍清单；只读，不下载。"
        case .cancel:
            lease = nil; ready = false; clearInputsAndSelection()
            status = "正在断开；先前清单不可沿用。"
        }
        return token
    }
    public func observe() async {
        guard observation == nil, let runtime else { return }
        let stream = await runtime.states()
        observation = Task { [weak self] in
            for await state in stream {
                guard !Task.isCancelled else { break }
                await self?.consume(state)
            }
        }
    }
    private func consume(_ state: ConnectionStatus) async {
        if download.active {
            // Native takeover retires the read-only discovery token. Preserve
            // the independently authorized batch, results, timing and inputs.
            lease = nil; ready = false; clearDiscoverySelection()
            clearReadOnlyProjection()
            status = "只读会话已移交显式授权批次；逐条同 SN 重认证与核对。"
            return
        }
        switch state {
        case .failed(let issue):
            let wasRead = readRevision == revision && active?.kind != .cancel
            let previous = operation
            endSession(Self.message(issue)) // stop/invalidate before any diagnostic await
            readRevision = nil
            if wasRead, let runtime {
                let terminalRevision = revision, message = Self.message(issue)
                // Publish progress synchronously: cleanup may not cooperate with
                // cancellation, but stopped/invalidated UI must remain truthful.
                presentReadDiagnostic(nil, delivery: .pendingSnapshot, message: message)
                readFailureDelivery = Task { [weak self] in
                    // Surface already captured evidence without waiting for read
                    // cleanup. Afterwards refresh so a specific error can replace
                    // a physical-notice fallback once that read has drained.
                    let initial = await runtime.readFailureDiagnostic()
                    guard self?.acceptsReadDiagnostic(terminalRevision) == true else { return }
                    self?.presentReadDiagnostic(initial, delivery: .pendingDrain, message: message)
                    await previous?.value
                    guard self?.acceptsReadDiagnostic(terminalRevision) == true else { return }
                    self?.presentReadDiagnostic(initial, delivery: .refreshingSnapshot, message: message)
                    let final = await runtime.readFailureDiagnostic()
                    guard self?.acceptsReadDiagnostic(terminalRevision) == true else { return }
                    let diagnostic = final ?? initial
                    self?.presentReadDiagnostic(diagnostic, delivery: diagnostic == nil ? .snapshotMissing : .complete, message: message)
                }
            }
        case .disconnected: endSession("已断开；先前清单不可沿用。")
        case .ready:
            guard let runtime, active?.kind != .scan, active?.kind != .cancel else { return }
            let observedRevision = revision
            do {
                let current = try await runtime.currentSession()
                try await runtime.verify(current)
                guard revision == observedRevision, !Task.isCancelled else { return }
                if let lease, lease != current { endSession("会话已变化；先前清单不可沿用。") }
                self.lease = current; ready = true
                status = "会话已就绪（固件 0.2.5 已核对）"
            } catch {
                if revision == observedRevision { endSession("会话不可用；先前清单不可沿用。") }
            }
        case .waitingForPermission, .scanning, .connecting, .authenticating, .selectionRequired, .idle:
            lease = nil; ready = false; clearClaim()
            switch state {
            case .waitingForPermission: status = "等待系统蓝牙授权；等待不计入扫描时限。"
            case .scanning(let attempt): status = "只读扫描 \(attempt)/2（每窗 15 秒）"
            case .connecting(let attempt): status = "连接 \(attempt)/3"
            case .authenticating: status = "正在正常认证及核对固件、设备身份"
            case .selectionRequired(let count): status = "发现 \(count) 个候选；待用户选择和连接。"
            default: status = "未连接；当次清单未确认。"
            }
        }
    }
    public static func message(_ issue: ConnectionIssue) -> String {
        switch issue {
        case .permissionDenied: "蓝牙权限未允许"
        case .bluetoothOff: "蓝牙已关闭"
        case .scanTimeout: "扫描初始化超时；未据此认定无设备"
        case .noDevice: "完整扫描窗内未发现候选"
        case .missingCredential, .invalidCredential: "需要本次显式配置的有效凭证"
        case .authenticationRejected: "认证被拒绝；不自动重试"
        case .ambiguousCandidates: "有多个候选；请明确选择"
        case .invalidSelection: "设备候选已失效；请重新扫描并选择设备后连接。"
        default: "会话失败或证据不符；已停止。请断开后重新读取。"
        }
    }
    @discardableResult private func run(_ kind: Kind, action: @escaping @MainActor (Operation) async throws -> Void) -> Bool {
        guard !busy else { return false }
        let token = begin(kind)
        operation = Task { [weak self] in
            guard let self else { return }
            defer { if accepts(token) { active = nil; busy = false } }
            do { try await action(token) }
            catch {
                guard accepts(token) else { return }
                abandonComparison(.readFailed)
                clearClaim()
                status = (error as? ConnectionIssue).map(Self.message) ?? "只读操作未通过；清单不得视为完整。请断开后重新读取。"
            }
        }
        return true
    }
    public func scan() {
        guard confirmed, !download.active, let runtime else { return }
        run(.scan) { [self] token in
            let found = try await runtime.discover()
            guard accepts(token), !Task.isCancelled else { return }
            candidates = found
            if candidates.count == 1 { selected = candidates.first?.id }
            status = "发现 \(candidates.count) 个候选；待用户选择和连接。"
        }
    }
    public func connect() {
        guard confirmed, !busy, !download.active, let runtime else { return }
        guard let selected, candidates.contains(where: { $0.id == selected }) else {
            status = Self.message(.invalidSelection)
            return
        }
        let device = deviceKey, transport = transportKey
        if run(.connect, action: { _ in
            try await runtime.connect(selected, device: device, transport: transport)
            // Readiness comes exclusively from the state stream, never from
            // this possibly late completion of an old connect invocation.
        }) { deviceKey = ""; transportKey = "" }
    }
    public func list() {
        guard ready, !download.active, lease != nil, let runtime else { return }
        run(.list) { [self] token in
            let result = try await runtime.refresh(), snapshot = result.snapshot
            try await runtime.verify(snapshot.session)
            guard accepts(token), !Task.isCancelled, ready else { return }
            guard token.session == lease, snapshot.session == lease else { throw SessionFailure.staleSession }
            if result.isDownloadReady { download.present(snapshot) }
            rows = snapshot.entries.enumerated().map { index, entry in
                "S\(String(format: "%03d", index + 1))   \(entry.recordedTime)   \(entry.byteCount) B"
            }
            let total = snapshot.independentCount.map(String.init) ?? "未知"
            let windows = snapshot.coveredRanges.map { "\($0.lowerBound)–\($0.upperBound)" }.joined(separator: ", ")
            summary = "设备独立计数 \(total)，严格解析 \(snapshot.entries.count) 条；覆盖 [\(windows)]。\(result.isDownloadReady ? "当次清单完整。" : "部分或未知，未通过完整性核对。")存储尾字段含义未知；无下载授权。"
            status = result.isDownloadReady ? "只读清单核对通过；真卡验收还需人工记录。" : "已停止；清单未通过完整性核对。"
        }
    }
    public var canCompare: Bool {
        ready && confirmed && !busy && !download.active && !download.busy && lease != nil && runtime is any ProbeListComparing
    }
    public func compare() {
        guard canCompare, let runtime = runtime as? any ProbeListComparing else { return }
        run(.compare) { [self] token in
            let value = try await runtime.compareListing { [weak self] progress in await self?.show(progress, for: token) }
            guard accepts(token), !Task.isCancelled else { return }
            guard ready, token.session == lease else { throw SessionFailure.staleSession }
            settleComparison(value)
            status = "清单对比已结束，结论见“对比两种读法”。如需下载，须另行读取完整清单。"
        }
    }
    private func show(_ progress: ProbeListProgress, for token: Operation) {
        guard accepts(token) else { return }
        comparisonStep = progress
    }
    public func cancel() async {
        if download.active || download.busy { await download.cancel() }
        if let cancellation {
            clearInputsAndSelection()
            await cancellation.value
            return
        }
        let previous = operation
        previous?.cancel()
        let token = begin(.cancel)
        let draining = Task { [self] in
            await runtime?.disconnect(); await previous?.value
            guard accepts(token) else { return }
            clearInputsAndSelection(); clearClaim(); status = "已断开；先前清单不可沿用。"
            active = nil; operation = nil; cancellation = nil; busy = false
        }
        cancellation = draining
        await draining.value
    }
}
