# KoeProbe：#15 Mac 只读清单验证

本票离线实现，**真卡基础验收待执行，#15 不可关闭**。没有运行 CoreBluetooth 扫描、连接、权限弹窗或本应用。Python 历史与合成结果不能替代 Swift 真卡证据；当次清单漏项、部分覆盖或未知计数均不放行。父票至少 6 条的 Swift 真卡跨批核对也仍待验收。

## 边界与归属

- `KoeTransport/CoreBluetooth` 只有字节、平台对象及物理连接代次，不依赖 KoeSession 或 UI；构造函数不创建 CBCentralManager。
- `Core` 薄适配层复用 SessionCoordinator 的发现、候选选择、认证与身份校验，以及 RecordingListing 的独立计数、分页、漂移和完整性检查。不修改 KoeSession 公共接口，不实现下载。
- `App` 仅 UI 状态在 MainActor 更新。启动只订阅内存状态，必须点击用户操作按钮才会访问蓝牙；搜索前确认本人设备可用及手机官方 App 断开。连接前仍需另行通知并取得当次实卡授权。
- 用户通过两个 SecureField 显式提供当次设备凭证与传输层配置，各 16 字节十六进制。只在进程内使用，连接后清空输入框，断开后清除配置。没有 `.env`、旧客户端、Keychain 或凭证文件回退；没有 OSLog/print 私人字段，也不把系统 NSError 文本显示为业务错误。
- 扫描采用 SessionCoordinator 单一 15 秒截止。适配器即时报告启动/发现并响应取消，不另起满窗定时器。授权等待与扫描初始化分别处理。每窗新 CBCentralManager；旧 manager 的回调按对象归属排除，不能用新扫描代次重贴标签。
- 每个物理连接使用独立 peripheral delegate、不可变 generation、严格 GATT 服务/特征与对象身份检查。9002 只接收等待中的 16B 认证响应，9102 只进入当前请求的控制响应窗。未知、错误、错通道、CRC、截断、超限或错代次均停止，不能过滤成成功。
- 控制发送前执行 ReadOnlyCommandPolicy，只允许既有存储/状态读及有界清单；不提供任意写入口。对时、下载、删除、清空、升级和上传均没有可执行路径。认证使用现有 SessionAuthenticator 与系统组件，不变更算法。
- 没有已证实的清单结束标记。原生驱动收集固定 **3 秒完整响应窗**，不会在第一帧或短暂安静时提前结束；最多 16 帧、32768B body，所有响应（含迟到错误）都参与判定。第二次控制请求不能复用该物理连接。3 秒是工程收集窗，不能证明窗外永无迟到通知；因此后续请求需要关闭旧连接并跨过真实 OS 断连回调屏障。
- ProbeLink 区分逻辑会话租约与物理连接代次。每次计数/清单请求先关闭旧物理连接，再建立新连接、正常认证并复核同一 SN。确认新物理包代次后才交给已验证的共享层；旧监听在主动关闭前解绑。物理连接 30 秒、认证 10 秒保护；Listing 每请求 60 秒故障保护容纳上述阶段，不改变扫描的 15 秒契约。OS 断连 5 秒无回调时只释放等待者，不释放原生连接槽，新连接仍被拒绝，绝不偷用旧连接。
- 存储响应严格要求 12B；首 4B 是独立计数，中 4B 是可用 KiB，末 4B **含义未知**。未知值不表示正在录音或空闲，也不构成下载授权。
- 本票没有导出或保存录音功能。窗口只显示本次临时代号、时间、大小、独立总数与覆盖范围；不显示 SN、平台地址或原始报文。

## 构建与离线验证

已存在的本机工具：XcodeGen 2.44.1、Xcode 27.3 (27C47)、Swift 6.4.4。实际使用 SDK 27.3、iOS 26.0 Simulator target；未验证实际 macOS/iOS 26 系统或 SDK 26。全程不启动应用或模拟器。

在仓库根设置一个新私有临时目录作为 `BUILD_ROOT`，生成物不入库：

```sh
BUILD_ROOT=$(mktemp -d /private/tmp/koe-probe-build.XXXXXX)
mkdir -p "$BUILD_ROOT/project"
xcodegen generate --spec apps/apple/project.yml --project "$BUILD_ROOT/project"
ln -s "$PWD/apps/apple/KoeProbe" "$BUILD_ROOT/project/KoeProbe"
ln -s "$PWD/apps/apple/KoeKit" "$BUILD_ROOT/project/KoeKit"
xcodebuild -project "$BUILD_ROOT/project/KoeProbe.xcodeproj" -scheme KoeProbe \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$BUILD_ROOT/derived" -clonedSourcePackagesDirPath "$BUILD_ROOT/packages" \
  -packageCachePath "$BUILD_ROOT/cache" -disablePackageRepositoryCache \
  -disableAutomaticPackageResolution -skipPackageUpdates build CODE_SIGNING_ALLOWED=NO
```

Xcode 的 SwiftPM 清单缓存可能仍写系统缓存；受限沙箱下需要正常构建审批，不能通过修改权限或宿主来绕过。只有本地包依赖，不需要下载依赖。

本轮执行的验证入口（Swift 使用私有 scratch/cache/config/security 路径、`--disable-automatic-resolution --disable-sandbox -Xswiftc -strict-concurrency=complete`；外层文件系统沙箱仍有效）：

```sh
swift test --package-path apps/apple/KoeKit
swift test --package-path apps/apple/KoeProbe
swift run --package-path apps/apple/KoeCLI KoeCLI contracts/p0/v1/receive.json
swift build --package-path apps/apple/KoeKit --triple arm64-apple-ios26.0-simulator --sdk <本机 iPhoneSimulator SDK>
python3.12 -B -m unittest discover -s tests -v
python3.12 -B tools/ci/check_contracts.py
git diff --check
```

合成替身覆盖权限拒绝、两次扫描初始化超时、断链与显式重连、独立计数 8 与窗口 1–5/6–8 完整一致、每请求新物理代次并重新认证、SN 改变/旧包代次在只读请求发送前停止、迟到错误、完整收集窗、CRC/截断/帧与字节限额及破坏性命令拒绝。不会实例化或调用真实 radio 的扫描/连接方法。

## 保留的真卡验收

用户稍后明确授权、先通知后再连接本人设备；手机官方 App 断开并避免自动同步。核对本次固件/身份、独立总数稳定与全部分段覆盖，仅记录脱敏状态。原生 GATT、回调时序、TCC 授权/拒绝、独立窗口实际启动以及真实断链重连均需现场验收；编译和合成替身不代表这些已经通过。没有本次 Swift 列全真卡清单证据前保持 #15 开放；父票 ≥6 条跨批条件单独保留。没有任何音频下载授权。

## 本轮离线结果（基线 f8c3a0b9f4ae5a7909046912b30dedd04e494a83）

| 验证入口 | 实际结果 |
|---|---|
| `swift test --package-path apps/apple/KoeKit` | 135 项、38 套件通过 |
| `swift test --package-path apps/apple/KoeProbe` | 7 项、2 套件通过（含 SN/物理包代次两个参数反例） |
| `swift run --package-path apps/apple/KoeCLI KoeCLI contracts/p0/v1/receive.json` | 清单 9/9；既有 CLI 明确将 44 个下载/Ogg 向量延期到下载票，不宣称已回放它们 |
| iOS `arm64-apple-ios26.0-simulator` 共享包编译 | 成功；SDK 27.3，未启动模拟器 |
| XcodeGen + `xcodebuild ... build CODE_SIGNING_ALLOWED=NO` | Mac .app 真实构建成功，未启动 |
| `codesign --force --sign - --timestamp=none <新构建的 KoeProbe.app>` / `codesign --verify --strict <同一 app>` | 本地 ad hoc 签名、验签成功；实际产物的蓝牙用途和独立 bundle ID 已读回核对 |
| Python 3.12 `-B -m unittest discover -s tests -v` | 完整 173 项通过，无平台跳过；包括既有无 BLE 原生模拟。沙箱内原生夹具编译失败，经正常审批后完整复跑通过 |
| Python 3.12 `-B tools/ci/check_contracts.py` | 9/36/8 共 53 个公开向量重建逐字节一致 |
| `git diff --check` + 12 个新增文件的空白检查 | 通过；没有暂存、提交、推送或改分支 |

| #15 验收项 | 状态 |
|---|---|
| 1. 模拟权限拒绝、扫描初始化超时、断开重连 | 离线通过 |
| 2. 通知后连接本人真卡，核对当次信息、稳定计数及覆盖 | **未执行，待用户稍后明确授权** |
| 3. 仅清单、不下载/对时、未知字段保持未知 | 离线代码及反例通过；真卡行为仍待验 |
| 4. 独立 KoeProbe、用途、MainActor UI、共享逻辑、隐私日志 | 工程真实编译与产物声明核对通过；独立窗口实际启动和 TCC 交互未执行 |
| 5. 全部基础验收且当次真卡列全后才关闭 | **未满足，保持开放**；父票 ≥6 条 Swift 真卡跨批仍待验 |
