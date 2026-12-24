import SwiftUI
import KoeProbeCore
import KoeSession
import KoeTransport

@main struct KoeProbeApp: App {
    @State private var model = ProbeModel(runtime: try? ProbeRuntime(radio: CoreBluetoothRadio()))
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
