import SwiftUI
import AppKit
import KoeProbeCore
import KoeSession
import KoeTransport
import KoeDownload

@main struct KoeProbeApp: App {
    @State private var model = ProbeModel(runtime: try? ProbeRuntime(radio: CoreBluetoothRadio()))
    @State private var showingSwitchConfirmation = false
    @State private var switchConfirmationOperation: UUID?
    var body: some Scene {
        WindowGroup("KoeProbe · 清单与显式授权下载") {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("GetSeed Mac 原生验证").font(.title2)
                    Text("扫描和列清单不授权下载。不会对时、删除、清卡、升级或上传；下载需下方另行确认。")
                    Toggle("本人设备可用、已停录且手机官方 App 已断开", isOn: $model.confirmed)
                    HStack {
                        Button("开始只读扫描", action: model.scan).disabled(!model.confirmed || model.busy || model.ready || model.download.active)
                        Picker("候选", selection: $model.selected) {
                            Text("请选择").tag(UUID?.none)
                            ForEach(Array(model.candidates.enumerated()), id: \.element.id) { index, card in Text("候选 \(index + 1)").tag(Optional(card.id)) }
                        }.disabled(model.download.active)
                    }
                    SecureField("本次设备凭证（32 个十六进制字符）", text: $model.deviceKey).disabled(model.download.active)
                    SecureField("本次传输层配置（32 个十六进制字符）", text: $model.transportKey).disabled(model.download.active)
                    Text("仅本进程、本次连接/授权批次使用。不读取 .env、旧凭证或旧录音，不写入磁盘或日志。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("连接所选设备", action: model.connect).disabled(model.busy || model.selected == nil || model.ready || !model.confirmed || model.download.active)
                        Button("读取完整清单", action: model.list).disabled(model.busy || !model.ready || model.download.active)
                        Button("断开 / 取消批次") { Task { await model.cancel() } }
                    }
                    Text(model.status).accessibilityIdentifier("probeStatus")
                    Text(model.summary).font(.callout)
                    ProbeListCompareView(model: model)
                    Divider()
                    Text("当次完整清单中明确选择下载目标").font(.headline)
                    if let snapshot = model.download.available {
                        ForEach(Array(snapshot.entries.enumerated()), id: \.offset) { index, row in
                            Toggle("S\(String(format: "%03d", index + 1)) · 设备时刻 \(row.recordedTime) · \(row.byteCount) B", isOn: Binding(
                                get: { model.download.selected.contains(index) },
                                set: { if $0 { model.download.selected.insert(index) } else { model.download.selected.remove(index) } }
                            )).disabled(model.download.active)
                        }
                    } else { Text("尚无可授权的完整清单；部分/未知清单不能下载。").foregroundStyle(.secondary) }
                    HStack {
                        Button("选择输出目录") { chooseOutput() }.disabled(model.download.active)
                        Text(model.download.outputDirectory?.path ?? "未选择输出目录").textSelection(.enabled)
                    }
                    Toggle("确认仅下载所选 \(model.download.selected.count) 条，设备保持停录", isOn: Binding(get: { model.download.targetsConfirmed }, set: { model.download.targetsConfirmed = $0 })).disabled(model.download.active)
                    Toggle("确认使用上述输出目录；完整校验后保存，不覆盖已有文件", isOn: Binding(get: { model.download.outputConfirmed }, set: { model.download.outputConfirmed = $0 })).disabled(model.download.active)
                    Button("确认并开始授权下载", action: model.download.start).disabled(!model.download.canStart || model.busy)
                    Text(model.download.status).accessibilityIdentifier("probeDownloadStatus")
                    Button("停止当前项（保留批次，手动从头重试）") {
                        Task { _ = await model.download.cancelCurrentDownload() }
                    }.disabled(!model.download.canStopCurrentDownload)
                    Text("停止当前项会等待旧连接安全关闭，不自动重发。断开 / 取消批次会撤销整批授权，两者不同。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let progress = model.download.progress {
                        Text("完成 \(progress.completedCount)/\(progress.items.count) · 有效字节 \(progress.receivedBytes)/\(progress.targetBytes) B · 跳过 \(progress.skippedCount) · 取消 \(progress.cancelledCount)")
                        if let fraction = progress.fraction { ProgressView(value: fraction).accessibilityIdentifier("probeBatchProgress") }
                        else { Text("无可统计的字节进度；不代表成功。") }
                        ForEach(Array(progress.items.enumerated()), id: \.element.id) { index, item in
                            VStack(alignment: .leading) {
                                Text("条目 \(index + 1)/\(progress.items.count) · \(item.id == model.download.currentItemID ? "当前" : "")\(ProbeNativeDownloadModel.stateText(model.download.itemStates[item.id] ?? item.state))")
                                Text("有效字节 \(item.received)/\(item.request.entry.byteCount) B")
                                ProgressView(value: Double(item.received), total: Double(item.request.entry.byteCount))
                                if item.state == .waiting {
                                    Button("立即切换到条目 \(index + 1)") {
                                        if model.download.requestImmediateSwitch(to: item.id) {
                                            switchConfirmationOperation = nil; showingSwitchConfirmation = true
                                        }
                                    }.disabled(!model.download.canRequestImmediateSwitch(to: item.id))
                                }
                            }
                        }
                    }
                    ForEach(model.download.reports, id: \.id) { report in
                        Text("条目 \(report.ordinal)：\(ProbeNativeDownloadModel.reportText(report))")
                            .foregroundStyle(report.requiresCardInspection ? .orange : .primary)
                    }
                    ProbeTimingReportView(presentation: model.download.timingPresentation)
                    HStack {
                        Button("手动重试失败下载") { model.download.control(.retry) }
                        Button("跳过失败项继续") { model.download.control(.skip) }
                        Button("核对通过后继续") { model.download.control(.resume) }
                        if let id = model.download.currentItemID {
                            Button("仅重新核对留存") { model.download.control(.recheck(id)) }
                        }
                    }.disabled(!model.download.canControl)
                    Text("100% 字节不代表校验通过。每条需下载前、下载后、重连后的完整清单核对；留存异常保留本机副本并停止。剩余时间未可靠估算，不显示。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(20)
            }.frame(minWidth: 820, minHeight: 680).task { await model.observe() }
                .confirmationDialog("确认立即切换？", isPresented: Binding(
                    get: { showingSwitchConfirmation && model.download.pendingSwitchTarget != nil },
                    set: {
                        showingSwitchConfirmation = $0
                        if !$0, switchConfirmationOperation == nil { model.download.cancelImmediateSwitchConfirmation() }
                    }
                )) {
                    Button("确认取消当前项并切换", role: .destructive) {
                        // Capture confirmation before SwiftUI dismisses the
                        // dialog; dismissal must not race away the pending ID.
                        let operation = UUID(); switchConfirmationOperation = operation
                        Task {
                            _ = await model.download.confirmImmediateSwitch()
                            if switchConfirmationOperation == operation { switchConfirmationOperation = nil }
                        }
                    }
                    Button("保持当前下载", role: .cancel) {
                        switchConfirmationOperation = nil; model.download.cancelImmediateSwitchConfirmation()
                    }
                } message: {
                    if let id = model.download.pendingSwitchTarget,
                       let index = model.download.progress?.items.firstIndex(where: { $0.id == id }) {
                        Text("目标：条目 \(index + 1)。\n" + ProbeNativeDownloadModel.immediateSwitchWarning)
                    } else { Text(ProbeNativeDownloadModel.immediateSwitchWarning) }
                }
        }
    }
    @MainActor private func chooseOutput() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
        if panel.runModal() == .OK { model.download.outputDirectory = panel.url }
    }
}

// Shows and copies only the conclusion, numbers and times of `ProbeListComparison`.
private struct ProbeListCompareView: View {
    let model: ProbeModel
    var body: some View {
        GroupBox("对比两种读法（#90，只读）") {
            VStack(alignment: .leading, spacing: 8) {
                Text("对同一张卡连续读两遍清单，再逐条比较。不下载，不写录音库。开始前请确认录音卡已停录。")
                Text(ProbeListComparison.planText).font(.caption).foregroundStyle(.secondary)
                Button("开始对比两种读法", action: model.compare).disabled(!model.canCompare)
                if let progress = model.comparisonProgress { Text(progress).monospacedDigit() }
                if let value = model.comparison {
                    Text(value.headline).font(.headline).foregroundStyle(value.outcome == .identical ? Color.primary : Color.red)
                        .accessibilityIdentifier("probeListCompareResult")
                    ForEach(Array(value.details.enumerated()), id: \.offset) { _, line in Text(line).monospacedDigit() }
                    Button("复制对比报告") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value.reportText, forType: .string)
                    }
                    Text("报告只含结论、条数和用时。").font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// Only strings from the timing whitelist reach this validation-window report.
private struct ProbeTimingReportView: View {
    let presentation: ProbeTimingPresentation
    var body: some View {
        GroupBox("授权批次计时报告") {
            VStack(alignment: .leading, spacing: 8) {
                Text(presentation.state)
                ForEach(Array(presentation.sections.enumerated()), id: \.offset) { _, section in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(section.title).font(.headline)
                        ForEach(Array(section.rateLines.enumerated()), id: \.offset) { _, line in Text(line).monospacedDigit() }
                        Text(section.countLine).monospacedDigit()
                        DisclosureGroup("阶段观测") {
                            ForEach(Array(section.phaseLines.enumerated()), id: \.offset) { _, line in Text(line) }
                        }
                    }
                }
                DisclosureGroup("逐段时长与结果（嵌套不可相加）") {
                    if presentation.stageLines.isEmpty { Text("未测（notMeasured）：尚无阶段区间。") }
                    ForEach(Array(presentation.stageLines.enumerated()), id: \.offset) { _, line in Text(line).monospacedDigit() }
                }
                ForEach(Array(presentation.notes.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityIdentifier("probeTimingReport")
    }
}
