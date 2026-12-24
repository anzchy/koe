# P1 #11 CI 与安全门禁

写入范围仅为 `.github/workflows/`、`tools/ci/` 与 `tests/test_ci*.py`。不涉及 #12–17，也不授权设备、凭证文件或个人录音访问。

工作流 `.github/workflows/koe-p1.yml` 使用 JSON 形式的合法 YAML，便于标准库解析和结构化测试，无需增加 Python YAML 依赖。五个独立 job：

| job | 必验内容 |
|---|---|
| python-contracts | 在私有临时树复制生成器重建 `receive.json`，逐字节比较；确认 9/36/8 共 53 个案例；运行全部 Python 离线回归 |
| swift-macos | 真正 macOS 26、Swift 6 严格并发下构建/测试 KoeKit，构建并用规定命令运行独立 KoeCLI，直接读仓库原始契约；另在无 Python PATH 的环境运行已编译 CLI |
| swift-ios | 独立使用 iOS 26 Simulator SDK、`arm64-apple-ios26.0-simulator` triple，只编译共享 KoeKit，不运行测试或 CLI |
| command-safety | 内存传输实际检验 Python 各发送器禁止删除/清空且仍可只读；单独执行 `swift test --package-path apps/apple/KoeKit --filter CommandSafety` 并核查 xUnit 报告确实执行了匹配测试 |
| credential-safety | Python AST、JSON 结构、SwiftParser/SwiftSyntax 语法树检查凭证字面量及直接/别名日志流；必须通过合成正反例 |

`macos-26` 是目标 runner 标签，不是可用性保证。手动触发可选择已配置的 `koe-macos-26` 自托管标签和兼容 Xcode 的 Developer 目录。脚本核实实际 OS、Xcode、Swift、SDK、HEAD；macOS 不是 26、iOS SDK 不是 26 或源码未集成时返回非零 `BLOCKED`，不静默跳过，不用 Linux/mock 代替 Apple 验收。若托管环境不可用，由发布负责人在符合要求的本机/自托管环境运行同样命令并保存版本、提交和结果。不能据此直接关闭 #11。

本工作树起始没有 Swift 产品源码。本机临时 Swift Testing 包只验证报告、零匹配及失败门禁；SwiftParser 合成源只验证检查工具，均不构成产品或 macOS 26/iOS 26 编译通过的证据。缺少 KoeKit 时 CommandSafety job 必须失败。过滤得到零测试、全部跳过、非对应套件或报告缺失/损坏，也必须失败；仅 `swift test` 退出 0 不够。

## 本地离线入口

从仓库根运行，无需第三方 Python 依赖或任何真实凭证：

```sh
python3 -B tools/ci/check_contracts.py
python3 -B tools/ci/command_guard.py
python3 -B tools/ci/credential_guard.py
python3 -B -m unittest discover -s tests -p 'test_ci*.py' -v
```

集成后在匹配的 Apple 环境运行：

```sh
bash tools/ci/apple_ci.sh macos
bash tools/ci/apple_ci.sh ios
python3 -B tools/ci/run_command_safety.py --package apps/apple/KoeKit
python3 -B tools/ci/swift_credential_guard.py
```

KoeCLI 和 KoeKit 各有独立 Package.swift；CLI 通过本地依赖引用 KoeKit。约定的完整回放命令保持为：

```sh
swift run --package-path apps/apple/KoeCLI KoeCLI contracts/p0/v1/receive.json
swift test --package-path apps/apple/KoeKit
```

## 安全检查的证据及边界

- 删除/清空的校验不是查找代码字符串：调用真实发送方法接入内存 sink，必须先证明只读命令能发送，再证明两个破坏性命令在写入前被拒绝。合成测试以 AST 删除真实 Python 发送器的拦截分支，在隔离目录运行该变异版本，CI 命令必须实际非零失败；无真机和网络。
- 凭证检查解析源码和 JSON 结构，识别敏感字段、常量拼接、常量字节构造及环境值的常见别名日志流；Swift 使用选定 Xcode 自带的 SwiftParser/SwiftSyntax，不下载或引入产品 Swift 包依赖。注释、普通说明字符串和布尔状态不会因含关键词直接被当作泄漏。
- 测试/支持模块仅允许明确公开的合成值（例如重复 `ab`）；生产模块不允许以此作为默认凭证。`.env` 若出现在待检查文件名单则直接阻断，不读取其内容。日志仅输出固定原因、行号与不含文件名的源编号，不输出原文、凭证或异常载荷。安全测试/编译器原始输出捕获且不上传，以免反例泄漏到 CI 日志。
- 静态规则是防回归门禁，不是完整的跨函数数据流证明；反射、动态生成代码等仍需人工审核。Swift 运行时的拦截以独立 CommandSafety 测试为准，不以静态源码检查替代。无 Python PATH 的 CLI 检查证明不依赖 PATH 中的 Python 命令，不声称系统绝对路径不存在 Python。
- Apple shell 脚本的模拟测试只验证命令编排与失败分支。真实平台通过必须来自产品源码和符合版本要求的实际工具链。本地临时报告夹具为适应嵌套沙箱，仅对固定合成清单禁用 SwiftPM 清单子沙箱；产品 CI 不使用这个测试选项。
