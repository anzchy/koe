# 共享 Swift 核心与验证工具分离

2026-12-24 · 已采纳 · P1 第三轮 Q21–Q23、Q27

Mac 与 iOS 需要复用同一套设备和下载逻辑，Mac 的蓝牙权限宿主、界面与故障注入工具各有独立用途。将它们并入正式运行模块会让平台依赖和测试行为进入另一端。

KoeKit 由 Swift Package Manager 管理，采用 Swift 6 严格并发，使用系统框架，P1 不引入第三方 Swift 包。会话与队列用 actor 隔离，调用方使用 async/await 和 AsyncSequence，界面更新归 MainActor。KoeCLI 和 XcodeGen 管理的 KoeProbe 是独立验证入口。KoeTestSupport 只供测试、模拟卡和验证工具使用。

[合成接收契约](../../contracts/p0/v1/README.md)由各端直接共用。Python 负责基准回归和向量重建，Swift 在无需 Python 的运行环境中读取相同样本。CI 分别验证 Python 回归、Swift 行为、iOS 编译与安全约束，避免各端独立复制样本后发生偏差。


## PR #9 共享契约与平台证据

01 交付设备身份、会话代次与发送结果、完整清单与复核、候选副本、下载结果和独立留存状态的最小接口及 KoeTestSupport 测试替身。02 负责连接会话；03 在 KoeSession 内负责清单与下载前候选；04 在 KoeDownload 内负责落盘后内容核对及临时副本清理。以独立模拟输入证明三票只依赖 01、不互等。发送结果未知按可能已发送处理，禁止自动重发。

托管 CI 缺少指定 macOS/Xcode 环境时，以符合 macOS 26 与 iOS 26 Simulator SDK 要求的本机或自托管 runner 完成同等真实构建测试，记录版本、命令、提交与结果；无法执行则待验收，不以 mock 或异平台检查替代。iPhone BLE 后台探针由 P4 实施负责人在 P4 开始前准备，不阻塞 P1。
