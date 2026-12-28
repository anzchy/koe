import Foundation
import Observation
import KoeSession
import KoeDownload
import KoeTransport

// Local UI scheduling seam, independent of the producer's measurement clock.
// It never supplies timestamps or rates to ProbeTimingReport.
struct ProbeDownloadDisplayClock: Sendable {
    let now: @MainActor @Sendable () -> Duration
    let sleepUntil: @Sendable (Duration) async throws -> Void
    static func continuous() -> Self {
        let origin = ContinuousClock.now
        return Self(now: { origin.duration(to: .now) }, sleepUntil: { deadline in
            try await ContinuousClock().sleep(until: origin.advanced(by: deadline))
        })
    }
}

@MainActor @Observable public final class ProbeNativeDownloadModel {
    public private(set) var available: ListSnapshot?
    public var selected: Set<Int> = [] { didSet { targetsConfirmed = false } }
    public var outputDirectory: URL? { didSet { outputConfirmed = false } }
    public var targetsConfirmed = false
    public var outputConfirmed = false
    public private(set) var active = false
    public private(set) var busy = false
    public private(set) var status = "未授权下载；先读取完整清单并明确选择目标。"
    public private(set) var batchState: ProbeBatchState = .idle
    public private(set) var progress: DownloadBatchSnapshot?
    public private(set) var itemStates: [UUID: DownloadItemState] = [:]
    public private(set) var reports: [ProbeBatchItemReport] = []
    public private(set) var currentItemID: UUID?
    public private(set) var pendingSwitchTarget: UUID?
    private var pendingSwitchCurrent: UUID?
    public static let immediateSwitchWarning = "立即切换会取消当前下载并等待旧连接关闭；以后重试被取消条目只能从头重新下载。取消确认不会打断当前下载。"
    public private(set) var timingPresentation = ProbeTimingPresentation(report: .notMeasured)
    private let runtime: (any ProbeNativeDownloadRunning)?
    private let displayClock: ProbeDownloadDisplayClock
    private var token = UUID()
    private var businessRevision: UInt64 = 0
    private var recoveryBusy = false
    private var recoveryOperation: UUID?
    private var pendingSettlement: ProbeBatchSnapshot?
    private enum RecoveryRequest: Sendable { case stopCurrent, switchTarget(UUID, expectedCurrent: UUID) }
    @ObservationIgnored private var recoveryTask: Task<Bool, Never>?
    private var lastNumbersAt: Duration?
    @ObservationIgnored private var pendingProgress: DownloadBatchSnapshot?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var flush: Task<Void, Never>?
    private var lastTimingAt: Duration?
    @ObservationIgnored private var timingFlush: Task<Void, Never>?
    private var timingRevision: UInt64 = 0
    @ObservationIgnored private var timingTask: Task<Void, Never>?
    @ObservationIgnored private var cancellation: Task<Void, Never>?
    @ObservationIgnored private var connectionDiagnosticTask: Task<Void, Never>?
    private var connectionDiagnosticRevision: UInt64 = 0
    @ObservationIgnored var onStartupFailure: (@MainActor () -> Void)?
    public convenience init(runtime: (any ProbeNativeDownloadRunning)?) {
        self.init(runtime: runtime, displayClock: .continuous())
    }
    init(runtime: (any ProbeNativeDownloadRunning)?, displayClock: ProbeDownloadDisplayClock) {
        self.runtime = runtime; self.displayClock = displayClock
    }
    deinit { task?.cancel(); recoveryTask?.cancel(); flush?.cancel(); timingTask?.cancel(); timingFlush?.cancel(); cancellation?.cancel(); connectionDiagnosticTask?.cancel() }
    public var canControl: Bool {
        guard active, !busy, !recoveryBusy, case .paused = batchState else { return false }
        return true
    }
    public var supported: Bool { runtime != nil }
    public var canStart: Bool { supported && !active && !busy && available != nil && !selected.isEmpty && outputDirectory != nil && targetsConfirmed && outputConfirmed }
    public func present(_ snapshot: ListSnapshot) {
        guard !active else { return }
        token = UUID(); businessRevision &+= 1; pendingSwitchTarget = nil; pendingSettlement = nil
        invalidateConnectionDiagnostic(); flush?.cancel(); flush = nil; resetTiming()
        available = snapshot.completeness == .complete ? snapshot : nil
        selected = []; targetsConfirmed = false; outputConfirmed = false
    }
    public func invalidateView() {
        guard !active else { return }
        // Revoking a read-only selection must not erase the last authorized
        // batch's final timing (notably App's parent cancellation path).
        // present/start establish the next display generation and reset it.
        available = nil; selected = []; targetsConfirmed = false; outputConfirmed = false
    }
    public func start() {
        guard canStart, let runtime, let available, let outputDirectory else { return }
        do {
            let rows = selected.sorted().compactMap { available.entries.indices.contains($0) ? available.entries[$0] : nil }
            guard rows.count == selected.count else { throw ProbeNativeDownloadFailure.invalidTarget }
            let grant = try ProbeNativeDownloadAuthorization(snapshot: available, targets: rows, outputDirectory: outputDirectory,
                confirmedTargets: targetsConfirmed, confirmedOutput: outputConfirmed)
            token = UUID(); let operation = token; businessRevision &+= 1; let revision = businessRevision
            pendingSwitchTarget = nil; pendingSettlement = nil; invalidateConnectionDiagnostic(); resetTiming()
            active = true; busy = true; batchState = .running; reports = []; progress = nil; itemStates = [:]
            status = "已显式授权所选目标和输出目录；串行下载，逐条核对并重连。"
            task = Task { [weak self] in
                do {
                    let result = try await runtime.runNativeBatch(grant) { [weak self] event in await self?.consume(event, operation: operation, revision: revision) }
                    self?.settled(result, operation: operation, revision: revision)
                } catch {
                    // A preflight error can leave the read-only session alive
                    // (for example when its in-memory keys have expired). Drain
                    // that session before unlocking scan/connect. A stale task
                    // must never cancel a newer batch.
                    guard self?.token == operation, self?.businessRevision == revision else { return }
                    await runtime.cancelNativeBatch()
                    self?.failed(error, operation: operation, revision: revision, duringStart: true)
                }
            }
        } catch { status = "授权条件未满足；未发送下载。请重新核对目标和目录。" }
    }
    public func control(_ action: ProbeNativeDownloadAction) {
        guard canControl, let runtime else { return }
        invalidateConnectionDiagnostic()
        businessRevision &+= 1; let revision = businessRevision
        pendingSwitchTarget = nil; pendingSettlement = nil
        busy = true; let operation = token
        timingRevision &+= 1; timingTask?.cancel(); timingFlush?.cancel(); timingFlush = nil
        task = Task { [weak self] in
            do {
                let result = try await runtime.controlNativeBatch(action) { [weak self] event in await self?.consume(event, operation: operation, revision: revision) }
                self?.settled(result, operation: operation, revision: revision)
            } catch { self?.failed(error, operation: operation, revision: revision) }
        }
    }
    public var canStopCurrentDownload: Bool {
        guard active, !recoveryBusy, case .running = batchState, let currentItemID,
              runtime is any ProbeNativeRecoveryControlling,
              let item = progress?.items.first(where: { $0.id == currentItemID }) else { return false }
        return [.connecting, .receiving, .awaitingCompletion, .awaitingWindowEnd, .validating].contains(item.state)
    }
    public func canRequestImmediateSwitch(to id: UUID) -> Bool {
        canStopCurrentDownload && id != currentItemID && progress?.items.first(where: { $0.id == id })?.state == .waiting
    }
    @discardableResult public func requestImmediateSwitch(to id: UUID) -> Bool {
        guard pendingSwitchTarget == nil, canRequestImmediateSwitch(to: id) else { return false }
        pendingSwitchTarget = id; pendingSwitchCurrent = currentItemID
        return true
    }
    public func cancelImmediateSwitchConfirmation() { pendingSwitchTarget = nil; pendingSwitchCurrent = nil }
    public func confirmImmediateSwitch() async -> Bool {
        guard let id = pendingSwitchTarget, let expectedCurrent = pendingSwitchCurrent, expectedCurrent == currentItemID else {
            cancelImmediateSwitchConfirmation(); return false
        }
        cancelImmediateSwitchConfirmation()
        guard canRequestImmediateSwitch(to: id) else { return false }
        return await performRecovery(.switchTarget(id, expectedCurrent: expectedCurrent))
    }
    public func cancelCurrentDownload() async -> Bool {
        guard canStopCurrentDownload else { return false }
        cancelImmediateSwitchConfirmation()
        return await performRecovery(.stopCurrent)
    }
    private func performRecovery(_ request: RecoveryRequest) async -> Bool {
        guard active, !recoveryBusy, let provider = runtime as? any ProbeNativeRecoveryControlling else { return false }
        let operation = token, revision = businessRevision
        let control = UUID(); recoveryOperation = control
        recoveryBusy = true; busy = true; pendingSettlement = nil
        invalidateConnectionDiagnostic()
        timingRevision &+= 1; timingTask?.cancel(); timingFlush?.cancel(); timingFlush = nil
        let recovery = Task<Bool, Never> { [weak self] in
            do {
                let result: ProbeBatchSnapshot
                let update: @Sendable (ProbeBatchEvent) async -> Void = { [weak self] event in
                    await self?.consume(event, operation: operation, revision: revision)
                }
                switch request {
                case .stopCurrent: result = try await provider.cancelCurrentNativeDownload(update: update)
                case .switchTarget(let id, let expectedCurrent):
                    result = try await provider.switchNativeDownload(to: id, expectedCurrent: expectedCurrent, confirmed: true, update: update)
                }
                guard !Task.isCancelled, let self, token == operation, businessRevision == revision,
                      recoveryOperation == control else { return false }
                let pending = pendingSettlement
                recoveryBusy = false; recoveryTask = nil; recoveryOperation = nil; pendingSettlement = nil
                switch request {
                case .stopCurrent:
                    // Stop joins the old Runtime monitor before exposing retry.
                    businessRevision &+= 1
                    settled(result, operation: operation, revision: businessRevision)
                case .switchTarget:
                    // The original task still owns events and final settlement
                    // for the new worker. Do not clear it or seal its revision.
                    if let pending { settled(pending, operation: operation, revision: revision) }
                    else { busy = task != nil }
                }
                return true
            } catch {
                guard let self, token == operation, businessRevision == revision,
                      recoveryOperation == control else { return false }
                recoveryBusy = false; recoveryTask = nil; recoveryOperation = nil
                if let result = pendingSettlement {
                    pendingSettlement = nil; businessRevision &+= 1
                    settled(result, operation: operation, revision: businessRevision)
                } else {
                    // Refusal keeps the original monitor owning its transfer
                    // and final result. Never cancel a valid current download.
                    busy = task != nil
                    let message: String
                    switch error as? ProbeBatchIssue {
                    case .some(.identityChanged): message = "设备身份或固件证据冲突；未执行切换，原授权不可沿用。"
                    case .some(.reselectRequired): message = "目标或选择证据已失效；未执行切换，请取消剩余批次后重新选择。"
                    default: message = "当前项控制未执行；未自动重发，当前批次仍按原状态处理。"
                    }
                    status = retentionAwareStatus(message)
                }
                return false
            }
        }
        recoveryTask = recovery
        return await recovery.value
    }
    public func cancel() async {
        if let cancellation { await cancellation.value; return }
        let previous = task
        let previousRecovery = recoveryTask
        token = UUID(); businessRevision &+= 1; pendingSwitchTarget = nil; pendingSettlement = nil
        recoveryOperation = nil
        recoveryBusy = true; previousRecovery?.cancel()
        invalidateConnectionDiagnostic(); busy = true; previous?.cancel(); flush?.cancel(); flush = nil
        let cleanup = Task { [self] in
            await runtime?.cancelNativeBatch(); await previous?.value; _ = await previousRecovery?.value
            recoveryBusy = false; recoveryTask = nil
            active = false; busy = false; task = nil; batchState = .cancelled
            targetsConfirmed = false; outputConfirmed = false; available = nil; selected = []
            status = "已取消并等待连接安全关闭；已完整保存的副本保留。"
            cancellation = nil
            finishNumbers(operation: token)
        }
        cancellation = cleanup
        await cleanup.value
    }
    func connectionDiagnosticDeliveryForTesting() -> Task<Void, Never>? { connectionDiagnosticTask }
    func waitForConnectionDiagnostic() async { await connectionDiagnosticTask?.value }
    private func invalidateConnectionDiagnostic() {
        connectionDiagnosticRevision &+= 1
        connectionDiagnosticTask?.cancel(); connectionDiagnosticTask = nil
    }
    private func requestConnectionDiagnostic(operation: UUID) {
        invalidateConnectionDiagnostic()
        guard operation == token, active, case .paused(let issue) = batchState,
              issue != .awaitingUserResume else { return }
        // Preserve saved/retention and stronger identity/anomaly facts before
        // awaiting an optional diagnostic provider. This is never a root cause.
        let base = retentionAwareStatus(status)
        status = base
        guard let provider = runtime as? any ProbeNativeConnectionDiagnosing else {
            status = base + " native_connect=not_measured"
            return
        }
        let revision = connectionDiagnosticRevision, state = batchState
        connectionDiagnosticTask = Task { [weak self] in
            let diagnostic = await provider.nativeConnectionDiagnostic()
            guard !Task.isCancelled, let self, token == operation,
                  connectionDiagnosticRevision == revision, active,
                  batchState == state else { return }
            status = base + " " + Self.connectionDiagnosticText(diagnostic)
        }
    }
    private func retentionAwareStatus(_ base: String) -> String {
        guard let report = reports.first(where: { $0.id == currentItemID }) ?? reports.last else { return base }
        let saved: Bool
        if case .saved = report.report.download { saved = true } else { saved = false }
        let copy = saved ? " 本机副本已保存；" : " "
        if report.issue == .identityChanged { return base + copy + "设备身份或固件证据冲突，原授权不可沿用。" }
        if report.outcome == .savedRetentionAnomalous { return base + copy + "卡上原件状态异常，请重新检查录音卡。" }
        if report.outcome == .savedOriginalAbsent { return base + copy + "卡上已找不到原录音。" }
        if let issue = report.issue, [.catalogChanged, .ambiguousOriginal, .invalidSelection, .reselectRequired].contains(issue) {
            return base + copy + "清单或选择证据已变化，需重新选择。"
        }
        if report.outcome == .savedRetentionUnknown { return base + copy + "卡上留存待确认。" }
        return base
    }
    private static func connectionDiagnosticText(_ value: BluetoothConnectionDiagnostic?) -> String {
        guard let value else { return "native_connect=not_measured" }
        // Every rendered token is from Kit's fixed enums/bounded scalar fields.
        // retire_last is recent recorded history, never a causal attribution.
        return "native_connect stage=\(value.stage.rawValue) reason=\(value.reason.rawValue) code=\(value.errorCode.rawValue) submitted=\(value.connectSubmitted ? "true" : "false") retire_last=\(value.lastRetireReason?.rawValue ?? "not_measured") elapsed_ms=\(value.elapsedMilliseconds)"
    }
    func waitUntilSettled() async {
        while true {
            let revision = businessRevision
            _ = await recoveryTask?.value; await task?.value
            if revision == businessRevision { return }
        }
    }
    func waitForTiming() async { await timingTask?.value }
    private func resetTiming() {
        timingRevision &+= 1; timingTask?.cancel(); timingTask = nil
        timingFlush?.cancel(); timingFlush = nil; lastTimingAt = nil
        flush?.cancel(); flush = nil; pendingProgress = nil; lastNumbersAt = nil
        timingPresentation = ProbeTimingPresentation(report: .notMeasured)
    }
    private func requestTiming(operation: UUID, immediate: Bool = true) {
        guard operation == token, let runtime else { return }
        timingRevision &+= 1; let revision = timingRevision
        timingTask?.cancel(); timingFlush?.cancel(); timingFlush = nil
        timingTask = Task { [weak self] in
            let report = await runtime.nativeTimingReport()
            guard !Task.isCancelled, let self, operation == token, revision == timingRevision else { return }
            let value = ProbeTimingPresentation(report: report)
            let now = displayClock.now()
            if !immediate, let previous = lastTimingAt, now - previous < .milliseconds(200) {
                // Query scheduling is gated with progress. Also gate publication:
                // a delayed getter must not make two numeric renders adjacent.
                timingFlush = Task { [weak self, displayClock] in
                    do { try await displayClock.sleepUntil(previous + .milliseconds(200)) } catch { return }
                    guard !Task.isCancelled, let self, operation == token, revision == timingRevision else { return }
                    timingFlush = nil; timingPresentation = value; lastTimingAt = displayClock.now()
                }
            } else { timingPresentation = value; lastTimingAt = now }
        }
    }
    private func consume(_ event: ProbeBatchEvent, operation: UUID, revision: UInt64) {
        guard operation == token, revision == businessRevision else { return }
        switch event {
        case .state(let state):
            guard batchState != state else { return }
            batchState = state; status = Self.batchText(state)
            if case .paused = state { status = retentionAwareStatus(status) }
            switch state {
            case .idle, .running: scheduleNumbers(operation: operation)
            default: finishNumbers(operation: operation)
            }
            return
        case .itemState(let id, let state): itemStates[id] = state; return
        case .auditing(let id, let point):
            currentItemID = id
            if pendingSwitchTarget != nil, pendingSwitchCurrent != id { cancelImmediateSwitchConfirmation() }
            switch point {
            case .before: status = "正在逐条核对下载前完整清单；未核对通过不发下载请求"
            case .after: status = "本机副本已保存，正在核对下载后卡上留存"
            case .reconnected: status = "正在再次重连并核对同卡完整清单；通过后才继续下一条"
            }
            scheduleNumbers(operation: operation)
            return // phase/status is immediate; ordinary numbers remain gated
        case .report(let report):
            reports.removeAll { $0.id == report.id }; reports.append(report); reports.sort { $0.ordinal < $1.ordinal }
        case .progress(let snapshot):
            currentItemID = snapshot.currentItemID
            if pendingSwitchTarget != nil, pendingSwitchCurrent != currentItemID { cancelImmediateSwitchConfirmation() }
            for item in snapshot.progress.items { itemStates[item.id] = item.state }
            updateProgress(snapshot.progress, operation: operation)
            return // periodic numeric reads share the progress gate below
        }
        finishNumbers(operation: operation)
    }
    private func updateProgress(_ value: DownloadBatchSnapshot, operation: UUID, immediate: Bool = false) {
        pendingProgress = value
        scheduleNumbers(operation: operation, immediate: immediate)
    }
    private func scheduleNumbers(operation: UUID, immediate: Bool = false) {
        let now = displayClock.now()
        if immediate {
            finishNumbers(operation: operation)
        } else if lastNumbersAt == nil || now - lastNumbersAt! >= .milliseconds(200) {
            flush?.cancel(); flush = nil
            publishNumbers(operation: operation)
        } else if flush == nil, let previous = lastNumbersAt {
            flush = Task { [weak self, displayClock] in
                do { try await displayClock.sleepUntil(previous + .milliseconds(200)) } catch { return }
                guard !Task.isCancelled, let self, operation == token else { return }
                flush = nil
                publishNumbers(operation: operation)
            }
        }
    }
    private func publishNumbers(operation: UUID, immediate: Bool = false) {
        guard operation == token else { return }
        if let pendingProgress {
            progress = pendingProgress; self.pendingProgress = nil
        }
        lastNumbersAt = displayClock.now()
        requestTiming(operation: operation, immediate: immediate)
    }
    private func finishNumbers(operation: UUID) {
        flush?.cancel(); flush = nil
        publishNumbers(operation: operation, immediate: true)
    }
    private func settled(_ snapshot: ProbeBatchSnapshot, operation: UUID, revision: UInt64) {
        guard operation == token, revision == businessRevision else { return }
        if recoveryBusy { pendingSettlement = snapshot; return }
        busy = false; task = nil; batchState = snapshot.state; currentItemID = snapshot.currentItemID
        reports = snapshot.reports
        for item in snapshot.progress.items { itemStates[item.id] = item.state }
        updateProgress(snapshot.progress, operation: operation, immediate: true)
        switch snapshot.state {
        case .completed, .partial, .cancelled:
            cancelImmediateSwitchConfirmation()
            active = false; available = nil; selected = []; targetsConfirmed = false; outputConfirmed = false
        default: break
        }
        status = Self.batchText(snapshot.state)
        if case .paused = snapshot.state, let currentItemID,
           let report = reports.first(where: { $0.id == currentItemID }), case .cancelled = report.report.download {
            status = "当前项已停止；整批授权仍保留，须手动从头重试并重新核对设备和完整清单。"
        }
        requestConnectionDiagnostic(operation: operation)
    }
    private func failed(_ error: any Error, operation: UUID, revision: UInt64, duringStart: Bool = false) {
        guard operation == token, revision == businessRevision else { return }
        busy = false; task = nil
        if duringStart {
            // No recoverable paused batch was returned. Expire its authority and
            // queued presentation callbacks before permitting another read/start.
            token = UUID(); businessRevision &+= 1; pendingSwitchTarget = nil; pendingSettlement = nil
            recoveryBusy = false; recoveryOperation = nil; recoveryTask?.cancel(); recoveryTask = nil
            invalidateConnectionDiagnostic(); flush?.cancel(); flush = nil
            pendingProgress = nil; lastNumbersAt = nil
            active = false; batchState = .idle
            available = nil; selected = []; targetsConfirmed = false; outputConfirmed = false
            progress = nil; itemStates = [:]; currentItemID = nil
            onStartupFailure?()
            status = "启动未成功，旧授权已撤销。请重新只读连卡并读取清单后再授权；没有自动重发。已保存副本保留。"
            requestTiming(operation: token)
            return
        }
        let hasSavedCurrent = reports.contains { report in
            guard report.id == currentItemID else { return false }
            if case .saved = report.report.download { return true }; return false
        }
        if error as? ProbeBatchIssue == .savedCopyCannotBeRedownloaded, hasSavedCurrent { status = "副本已完整保存；只能重新核对留存，不重复下载。" }
        else { status = "下载或核对未通过；未自动重发。保留本机完整副本，请重新检查。" }
        finishNumbers(operation: operation)
        requestConnectionDiagnostic(operation: operation)
    }
    public static func stateText(_ state: DownloadItemState) -> String {
        switch state {
        case .waiting: "等待下载"
        case .connecting: "正在连接并核对同一设备"
        case .receiving: "正在接收有效字节"
        case .awaitingCompletion: "字节收齐，等待完成信号"
        case .awaitingWindowEnd: "完成信号已到，等待物理连接隔离"
        case .validating: "正在完整性校验与落盘"
        case .saved: "已保存到本机"
        case .failed: "下载失败，可手动重试"
        case .cancelled: "已取消"
        case .skipped: "已跳过（保留失败历史）"
        }
    }
    public static func reportText(_ value: ProbeBatchItemReport) -> String {
        switch value.outcome {
        case .downloadSucceeded: "下载成功，卡上留存核对通过"
        case .savedRetentionUnknown: "下载成功，卡上状态待确认"
        case .savedOriginalAbsent: "下载成功，卡上已找不到原录音"
        case .savedRetentionAnomalous: "下载成功，卡上原件状态异常；请重新检查录音卡"
        case .downloadFailed: "下载失败，可重新下载"
        }
    }
    private static func batchText(_ state: ProbeBatchState) -> String {
        switch state {
        case .idle: "尚未开始；无下载授权"
        case .running: "串行下载及逐条留存核对中；核对通过前不发下一条"
        case .paused: "已暂停；先核对设备与清单，再手动决定重试、跳过或重查留存"
        case .completed: "所选批次及逐条留存核对通过；不代表长录音或其他固件验收"
        case .partial: "部分完成；失败、跳过或取消不计为全部成功"
        case .cancelled: "已取消；完整本机副本保留"
        }
    }
}
