# KoeProbe：只读清单与显式授权下载验证

本树已集成 #15 原生只读路径及 #16 的批次协调器、原生下载 source、Runtime 和 UI。**实现、编译和合成测试不代表真卡验收通过**：#15 当次真卡完整清单、父票至少 6 条 Swift 跨批证据、#16 一短一长同源 Python/Swift 对照、真实留存及现场 TCC/回调时序仍待另行明确授权验收。本次集成只离线实现与构建，不启动应用、模拟器或蓝牙，不读取真实凭证或录音，不真实下载。

## 当前能力与授权边界

- 连接、认证、清单和下载接入由 KoeKit 的 `BluetoothCardAccess` 实现，App 与 KoeProbe 共用一份。本目录只保留批次核对、计时实验、诊断文本和界面。
- 搜索、连接、认证和列清单仍是独立的只读流程，**列清单不构成下载授权**。构造 CoreBluetoothRadio 不创建 CBCentralManager，启动状态订阅不会扫描或自动连接；只有明确用户操作才进入平台操作。
- 下载必须基于当次完整清单，明确选择所选卡上录音，并分别确认目标与输出目录后点击开始。部分、未知计数、漏项、会话/身份或清单证据不符均不放行；临时代号、平台 UUID 和清单序号不作为录音长期身份。
- 下载走独立窄能力 API，按既有 P0 请求格式发送所选原文件名；不开放任意控制写。旧 ReadOnlyCommandPolicy、只读连接入口（现为 KoeKit 的 BluetoothSessionLink）及其反例保持原边界，不因增加下载而允许下载命令进入旧只读路径。不会自动下载或自动重发，不执行自动对时、删除、清卡、升级或上传。
- 每次物理连接严格校验 GATT 服务、特征、通知通道、不可变 generation 和对象归属，正常认证并复核同一 SN。原生响应绑定物理代次与下载 attempt，旧对象不重贴代次。关闭需跨过真实断连或旧 manager 退休/隔离屏障，下一条不能抢跑。
- 原有控制请求的响应窗最长 3 秒；读清单时，除最后一次总数核对外，条数或该页录音收齐即提前结束并关闭连接，之后才到的内容不再检查；没收齐仍等满。最后一次总数核对总是等满；普通读取之后连接保持打开并继续监听，下载授权下每个请求后都关闭连接（见 `docs/validation/ticket90-list-speed.md`）。响应窗仍使用 16 帧、32768 B 正文预算；在窗口结束之前，长度、CRC、推送及错误检查保持不变。下载音频流不套用控制窗的 3 秒总时限：单帧正文仍受 8192 B 上限保护，KoeDownload 按有效字节执行停滞与完成信号期限、覆盖/Ogg/内容校验和安全落盘。5 秒无 OS 断连回调的隔离退役是关闭屏障，不是音频传输总时限。
- “对比两种读法”（#90）在连接并认证后由用户点击才开始。它对同一张卡、同一次会话连续读两遍清单：第 1 遍每个请求等满 3 秒，第 2 遍收齐就结束；然后比较文件名、录制时间、大小、顺序和总数。
  - 结论只有一致、不一致、没有完成三种。后两种都提示不要下载；一致但收齐之后仍有内容到达时，也提示先不要下载。
  - 旧规则只对第 1 遍新开的连接有效，由 KoeProbe 的 `ProbeComparisonRadio` 实现，KoeKit 没有改动。其他读取和所有下载使用原来的连接。
  - 只发送 0x42 和 0x43。对比期间不能开始下载或其他读取，已有下载授权时也不能开始对比。对比结束后，对比得到的清单和之前读到的清单都作废，下载前须重新读取。
  - 可复制的报告只含结论、条数和用时。操作步骤见 `docs/validation/ticket90-list-speed.md` 的“真卡对比步骤”。
- ProbeBatchCoordinator 按每条下载前、下载后及再次重连后的完整清单核对顺序放行；核对通过前不启动下一条。下载结果与卡上留存状态分别记录，留存异常保留本机完整副本和观察，不推定删除原因，要求重新检查卡片。已保存但留存待确认时只重查清单，不重复下载。
- 两个 SecureField 只接收本次显式提供的设备凭证和传输层配置，各 16 字节十六进制。普通只读会话失败或断开会清除配置；另行确认的下载批次只在进程内持有其正常重认证所需材料，批次结束或取消后清除。没有 .env、旧客户端、Keychain 或凭证文件回退，不落盘，不把凭证、SN、原始报文、录音正文或系统 NSError 文本写入日志。
- UI 只在 MainActor 更新，选择、授权目标、目录、单条与整批有效字节进度和结果均显式呈现。剩余时间无法可靠估算时不显示。仅字节达到 100% 不等于校验、保存或留存通过。
- 存储响应要求完整 12 B，首 4 B 为独立计数，中 4 B 为可用 KiB；末 4 B **含义未知**。未知尾字段不表示空闲或正在录音，不能代替本人停录确认或构成下载授权。

## 本树合成验证与正式构建

从仓库根运行；只使用仓库公开合成契约与私有临时输出。KoeProbe 的本地包依赖显式链接已有 KoeSession、KoeTransport、KoeProtocol、KoeDownload 产品，不需要下载外部依赖。当前 Info.plist 与 XcodeGen spec 的用途声明必须一致，准确说明只有另行显式授权目标和目录后才下载所选录音；集成后不再使用“当前实现不会下载”的旧用途声明。

```sh
swift test --disable-sandbox --package-path apps/apple/KoeKit
swift test --disable-sandbox --package-path apps/apple/KoeProbe
swift build --disable-sandbox --package-path apps/apple/KoeKit \
  --scratch-path apps/apple/KoeKit/.build/ios-integration16 \
  --triple arm64-apple-ios26.0-simulator \
  --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)"
```

`--disable-sandbox` 仅关闭 SwiftPM 自己的嵌套清单/宏构建沙箱；不扩大外层文件、设备或网络权限。它不能代替 Xcode 工程构建。正式 Mac 应用必须使用现有 XcodeGen spec 和 xcodebuild；不得把单独 swiftc 链接当成该工程构建通过。

```sh
KOE_BUILD_ROOT=$(mktemp -d /private/tmp/koe16-integration.XXXXXX)
mkdir -p "$KOE_BUILD_ROOT/project"
xcodegen generate --spec apps/apple/project.yml --project "$KOE_BUILD_ROOT/project"
ln -s "$PWD/apps/apple/KoeProbe" "$KOE_BUILD_ROOT/project/KoeProbe"
ln -s "$PWD/apps/apple/KoeKit" "$KOE_BUILD_ROOT/project/KoeKit"
xcodebuild -project "$KOE_BUILD_ROOT/project/KoeProbe.xcodeproj" -scheme KoeProbe \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$KOE_BUILD_ROOT/derived" \
  -clonedSourcePackagesDirPath "$KOE_BUILD_ROOT/packages" \
  -packageCachePath "$KOE_BUILD_ROOT/cache" -disablePackageRepositoryCache \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  build CODE_SIGNING_ALLOWED=NO
```

如 Xcode 仍需写系统 SwiftPM 清单缓存，按运行环境正常申请构建权限；不修改系统缓存权限、宿主或签名环境绕过。审批入口不可用或拒绝时，准确记录 BLOCKED，不以其他构建结果冒充正式应用构建成功。产物存在时只静态读回 bundle 用途声明、最低系统版本及本地产品链接，不启动产物。

## 2026-12-25 本树集成 R1 实际结果

基线 `e6953bd8ef1d421e2de559f33e832e8aba575cd2`，分支 `task/16-integration-r1`。只同步用途与说明，不改产品标准、库逻辑、包依赖或旧测试。本树已经包含两位实现者的文件；以下 Probe 测试直接运行本树包，没有使用私有 API 镜像。

| 验证 | 实际结果 |
|---|---|
| `swift test --disable-sandbox --disable-automatic-resolution --package-path apps/apple/KoeKit` | 205 项、62 套件通过 |
| `swift test --disable-sandbox --disable-automatic-resolution --package-path apps/apple/KoeProbe` | 50 项、18 套件通过；既有只读及本轮集成合成验证均保留 |
| `swift build --disable-sandbox --disable-automatic-resolution --package-path apps/apple/KoeKit --scratch-path apps/apple/KoeKit/.build/ios-integration16 --triple arm64-apple-ios26.0-simulator --sdk <实际 iPhoneSimulator27.3.sdk 路径>` | 共享包编译通过；目标 26.0、SDK 27.3，未启动模拟器 |
| XcodeGen 2.44.1 生成现有工程 | 通过；本地项目引用 KoeProbeCore，Core 包声明既有 KoeSession/KoeTransport/KoeProtocol/KoeDownload 产品 |
| 正式 `xcodebuild … build CODE_SIGNING_ALLOWED=NO` | **BLOCKED，退出 74**：无法写入系统 SwiftPM `manifests/ManifestLoading/koeprobe.dia`（Operation not permitted），在包解析阶段停止 |
| Info.plist 与 project.yml 用途声明、生成工程及产品依赖静态核对 | 通过；两处用途完全一致，bundle ID、最低系统设置和已有本地产品未改 |
| 新应用 bundle 用途及实际链接核对 | **BLOCKED**：该次正式构建没有生成 .app，不能用旧产物、测试 bundle 或单独 swiftc 结果替代 |
| 三文件范围、历史 #15/#22 文本原样保留、`git diff --check` | 通过 |

实际 Swift 6.4.4、Xcode 27.3 (27C47)、macOS 27.0.1 (26A434)、SDK 27.3。部署目标 26.0 的编译不等于在 26.x 系统或 SDK 上执行。没有运行应用、扫描/连接设备或真实下载，没有读取真实凭证或录音。

原始日志和静态核对回执位于 `/private/tmp/koe16-integration-r1.PsqBo2/`：`xcodebuild.log`、`kit-tests.log`、`probe-tests.log`、`ios-build.log`、各命令 `.status` 以及 `static-verification.json`。此会话审批策略为 `never`，没有提权请求入口，未修改系统权限或宿主绕过。Delegator 已收到失败状态，将在停写交接后另用正常沙箱审批独立执行正式工程构建；本轮不继续重试。

本轮完整正式构建命令（工程已由上文 XcodeGen 生成）：

```sh
xcodebuild -project /private/tmp/koe16-integration-r1.PsqBo2/project/KoeProbe.xcodeproj \
  -scheme KoeProbe -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /private/tmp/koe16-integration-r1.PsqBo2/derived \
  -clonedSourcePackagesDirPath /private/tmp/koe16-integration-r1.PsqBo2/packages \
  -packageCachePath /private/tmp/koe16-integration-r1.PsqBo2/cache \
  -disablePackageRepositoryCache -disableAutomaticPackageResolution -skipPackageUpdates \
  build CODE_SIGNING_ALLOWED=NO
```

## 尚未执行的现场验收

操作设备前须另行明确授权，并确认本人设备、停录状态、手机官方 App 已断开、样本和范围。没有本次真卡列全证据前不关闭 #15，父票 ≥6 条跨批仍独立必验。#16 真卡下载、同源字节/SHA-256/整段解码、下载后及重连后留存、真实 TCC 和原生时序未执行；旧原件缺失时须按 Q20 另行授权重建同源基准，工具限制不能降低完整性要求。真实 26.x OS/SDK 与实机性能也不能由更高版本 SDK 的部署目标编译推定通过。

以下 #15 / #22 记录属于当时仅只读版本的历史结果。“不实现下载”“没有音频下载授权”等历史语义仅描述相应历史轮次，不追认本轮任何设备授权，也不取消当前只读入口的限制。

## 历史 #15 首轮离线结果（基线 f8c3a0b9f4ae5a7909046912b30dedd04e494a83）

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

## #22 R1 离线整改（基线 b1e6c704a5819baf57b308e92ffa5d498ff39226）

- 原生资源所有权抽为不依赖 CoreBluetooth 实例的 `BluetoothDriverLifecycle`。驱动实际使用同一退休、等待连接、真实断连放行和对象隔离方法。poweredOff / unauthorized / unsupported / resetting 在扫描未启动或已 started 时均立即失败，清理扫描、授权、连接获取、认证读取、响应窗、关闭等待及通知流；取消 connecting 同样不依赖 OS 回调才能释放资源。
- closing 槽上的下一次连接排队等真实断连，不以 busy 消耗协调器重试。无回调则退休旧 manager，隔离旧 delegate/peripheral 并清空发现对象，再使用新 manager 和不同 peripheral 对象恢复同一已选 token；仍执行正常认证与 SN 核对。旧对象和旧代次不能放行新请求，新扫描前清除旧发现对象/重连 token。
- Probe 的故障期限不再等待不合作的迟到连接回调。结果、超时与取消只有一个所有者；丢弃的连接异步 close，取消刚好发生在所有权转移边界时也回收。测试包含超时/取消后迟到返回，以及 24 次受控同时完成竞争，不使用短 sleep。
- 连接失败、会话 failed/disconnected、显式断开均清除进程内凭证，断言 `keys()` 抛 missingCredential；正常 ready 会话保持有效配置。过期状态事件不能清除新 ready 会话的配置。已取消的认证/清单读取在入口停止，不触发读写。
- Probe 包忽略 `.build/`、`.swiftpm/`。没有修改 KoeSession、下载模块或任何认证算法，没有实例化真实 manager 或启动 app。

本轮先运行反例，真实复现凭证残留以及超时/取消调用等待并漏关迟到连接，再修复。最终命令沿用上文私有 scratch/cache/config/security 和严格并发参数：

| 验证 | 结果 |
|---|---|
| `swift test --package-path apps/apple/KoeKit` | 138 项、39 套件通过；原生状态机新增 3 个参数化测试方法覆盖 11 组情形 |
| `swift test --package-path apps/apple/KoeProbe` | 12 项、4 套件通过 |
| `xcodegen generate` + `xcodebuild … build CODE_SIGNING_ALLOWED=NO` | Mac 应用真实构建成功；未运行 |
| iOS `arm64-apple-ios26.0-simulator` 共享包编译 | 成功，SDK 27.3，未启动模拟器 |
| `git diff --check` 与新增 `.gitignore` 空白检查 | 通过 |

实际 Xcode 27.3 / Swift 6.4.4，SDK 27.3；没有声称实测 OS/SDK 26。原 #15 的真卡清单、TCC、窗口启动和真实 OS 回调时序仍待授权现场验收，不关闭本票。没有真实设备、凭证、录音或外网操作，没有暂存/提交/推送。

## #22 R2 离线整改（基线 72ba26450b76769cfd3bad684e02d236477f3aad）

- 按三端规划 §5.1 的主动 `0x0140` / `0x0150` 以及 P0 `_dispatch` 的既有行为，9102 在整个物理代次使用连续接收器。窗外和窗内都先完整解析长度/CRC、核对代次并计算资源预算，只有这两个精确命令被丢弃，不记为请求响应或 Listing 条目。不读取或推断其状态字段；未知、0545、其他请求响应和下载帧仍失败。通知分片跨越请求开始边界时保留同一 decoder，不能重置后误当响应。仅收到主动通知不能证明空清单，仍超时。
- 主动通知与请求响应共用同一物理代次 16 帧、32768B body 与原始字节预算；忽略不会绕过限额。没有延长 3 秒收集窗，没有允许第二次请求复用旧物理连接。
- 可测 `ProbeModel` 提取到 Probe 的 Core，App 仅保留窗口和绑定。扫描/连接/读取开始时同步撤销旧 rows、完整摘要及成功 status；failed/disconnected 同样立即撤销并使旧操作失效。每个异步呈现绑定操作令牌、当前已验证 SessionContext 和代次；结果返回后再次核对，旧结果不能覆盖失败或新会话。ready=true 只由经过当前会话核对的状态流事件设置，connect 的 await 成功不设置 ready。
- 模型测试只注入合成 runtime，覆盖成功正例、三个操作开始、failed/disconnected、迟到 connect/list、返回后验证挂起期间失败、新代次不能被旧结果填充，以及没有 ready 事件时不能声明就绪。

真实 RED：主动通知正例被原接收器拒绝（1 处失败）；提取但未修复的 UI 模型出现摘要残留和迟到成功覆盖（13 处失败）。最终独立回归命令沿用上文私有目录与 Swift 6 严格并发参数：

| 验证 | 结果 |
|---|---|
| `swift test --package-path apps/apple/KoeKit` | 144 项、40 套件通过 |
| `swift test --package-path apps/apple/KoeProbe` | 18 项、5 套件通过 |
| `xcodegen generate` + `xcodebuild … build CODE_SIGNING_ALLOWED=NO` | Mac app 真实构建成功；未运行 |
| iOS `arm64-apple-ios26.0-simulator` 共享包编译 | 成功，使用 SDK 27.3，未启动模拟器 |
| 差异及新增模型/测试文件空白检查 | 通过 |

实际 Swift 6.4.4、Xcode 27.3 (27C47)，SDK 27.3。主动通知容忍仅依据仓库资料和离线合成测试，不代表已在真卡上证明。没有实例化真实 manager、启动 app、连接设备或读取凭证/录音；真实 26 系统/SDK、TCC、原生时序和真卡列全清单仍待验收，#15 不关闭。没有暂存、提交、推送或 GitHub 操作。

## #22 R3 离线整改（基线 91cbf9c5f2716411b24e73650503fd90a3c7d864）

仅修改 `Core/ProbeModel.swift`、`Tests/ProbeModelTests.swift` 和本说明。开始取消时同步清空输入、候选和选择并撤销旧呈现；取消期间 failed/disconnected 只失效 lease、ready 和旧摘要，不改变取消令牌或提前释放 busy。单一收尾任务等待 runtime.disconnect 和先前操作均结束后再释放 busy；重复取消等待同一任务，不重复发起 disconnect。收尾结束后新的取消可以正常建立自己的收尾任务。

使用可控合成 runtime：disconnect 先发 disconnected 再挂起，另覆盖其间 failed、挂起 list、禁止提前开始扫描、重复取消及之后的新取消。RED 实际产生 18 处失败；修复后全部通过，不使用短 sleep 或真实蓝牙对象。

| 最终验证命令（沿用私有输出目录及 Swift 6 严格并发参数） | 结果 |
|---|---|
| `swift test --package-path apps/apple/KoeKit` | 当前基线全量 201 项、60 套件通过 |
| `swift test --package-path apps/apple/KoeProbe` | 20 项、5 套件通过 |
| `xcodegen generate` + `xcodebuild … build CODE_SIGNING_ALLOWED=NO` | Mac app 真实构建成功，未启动 |
| iOS `arm64-apple-ios26.0-simulator` 共享包编译 | 成功，SDK 27.3，未运行模拟器 |
| `git diff --check` | 通过 |

本轮独立日志目录：`/private/tmp/koe-22-r3-3qmqpjon/`，分别保留 red、kit-tests、probe-tests、app-build 和 ios 日志。实际 Xcode 27.3 / Swift 6.4.4；没有声称在真实 26 OS/SDK 运行。未接触硬件、凭证或录音，未启动 app、实例化真实 manager、暂存、提交或推送。原 #15 现场验收仍待执行，不关闭。

## #17 离线性能实验数据模块

`ProbePerformanceExperiment` 只做预检、交替数据计划、记录和比较，不运行下载、不提供 B/C enable 入口。默认 A。当前同连接单窗口和缺少独立流归属的条件下，B/C 在发送优化请求前因证据不足安全退出；attempt 标识不能证明独立通道。这不判定硬件永久不支持。

本轮实现与合成测试、真实中断验收、真实 A/B/C 实验分别记录。真实操作均需各自明确授权；#16/P0 的历史时间不能代替 #17 同轮至少三次 A。完整规则及待验清单见 [#17 验证记录](../../../docs/validation/ticket17-recovery-and-performance.md)。测试数量和结果以对应版本的实际构建日志为准；上方历史表格仅描述标注轮次。

```sh
swift test --disable-sandbox --disable-automatic-resolution --package-path apps/apple/KoeProbe --filter '^KoeProbeTests[.]ProbePerformanceExperimentTests/'
swift test --disable-sandbox --disable-automatic-resolution --package-path apps/apple/KoeProbe --filter '^KoeProbeTests[.]ProbePerformance(Ledger|Overlap)Tests/'
```

以上入口仅使用合成数据；性能记录携带不可变条目报告的进程内私有数据，不能直接 stringify、序列化或写入日志。对外只使用脱敏上下文、计时与聚合结论，合成重叠不能称为设备并行。
