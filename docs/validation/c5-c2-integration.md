# C5 吸收 C2：组合候选交接

任务：`C5-PR45-C2-SYNC-R1A`。基线为 C5 `ade275a8ae4ecba2336081ff6255cc6db12542c0` 与已验收 C2 `a6d844bc91404e8b1c944dbe829277cf3dd7280b` 的未提交合并。本记录不是组合验收通过声明。

## 合并结果与保留边界

两份 Store 冲突文件采用 C2 对应文件的完整内容。逐行比较确认其包含 C5 原有持久卷 UUID、v1 严格验证后升级、v2 inode/卷匹配和发布凭据校验；差异为 M2 共享 FD 的锁范围及默认关闭的 inspection 测试钩子。文件与 C2 Git 对象字节一致。

`validateLocked` 仅供已持锁范围调用；文件名、metadata 与根 FD 检查和 release 共用同一互斥锁。内容哈希使用 inspector 自有文件 FD，在目录借用范围外运行，最后重新核对对象和名字。保留异常处理、属性漂移待核对、alias 归属、单链接校验与发布恢复的 v2 锚定条件。未修改 P1 默认持久层政策或生产 manifest/lock。

中央业务迁移仍按 C2→C5 登记。自动合并的 46 个文件通过冻结 SHA 核对，包括现有测试、迁移登记与 `tools/ci/apple_ci.sh`；无冻结文件变动。shell 中 PR46Host 与 RetentionProcessHarness 的准备各一次且均在 Kit 全量测试前，失败路径阻断消费者。shell 保持原字节。

受保护 checker 未修改，仍有原始冲突；组合候选与统一 diff 单独交 root 审阅应用。候选保留两侧 helper 准备、输入/锁验证、构建失败阻断和构建证据；两套前置都只在 `koekit-tests` 消费路径执行。未引入 PR49 的 wrapper 或政策实现。

## 最短危险序列与独立期望

| 序列 | 独立期望与控制 |
| --- | --- |
| 有关联副本与 Q32 两次观察→改为真实 v1 格式→升级→检查文件→追加待确认→重开 | 升至 v2，检查回调实测锁不可获取；原录音/副本/两次观察不变；异常不被待确认覆盖；独立 helper 进程读回相同历史。 |
| v2 历史设备编号变化→重开；再改错误卷 UUID→重开 | 前者按稳定卷身份保留历史；后者拒绝且不重写数据库、身份文件或音频。该控制不声称实际重启或换卷已验证。 |
| 严格检查在共享 FD 边界中止→尝试写有副本关联的留存事实 | 不虚构登记或留存关联，完整文件保留；逻辑录音/副本/留存事实计数均为零。 |
| 两套 helper 共存→任一准备/输入/构建失败 | Kit 测试不得执行，旧二进制不能绕过失败；成功时各准备一次且先于消费者。 |
| Probe-only 或 App-only 执行计划 | 不增加 Store helper 准备或相关构建回执。 |

## 实际检查与待执行项

- **候选 Python/mock PASS：27 项，0 failure/error/skip。** 包含既有 retention/CLI/PR46 输入、锁、构建与消费者阻断控制及组合控制。实际执行的是候选 checker 的 Python 逻辑和合成工具适配器；没有执行 Swift、resolve、App 或实际 helper 二进制。
- **候选反例：4/4 检出。** 内存副本分别移除 retention/PR46 准备、将其错误扩展到 Probe 路径，均被断言检出，无语法或运行异常。它们不是生产行为 RED。
- **静态 PASS：** shell `bash -n`、两个 helper 的唯一性与先后关系、46 个冻结文件 SHA、两份 Store 文件与 C2 Git 对象相等、受保护 checker 原始 SHA 不变、授权 Store 差异 whitespace 检查。
- **未执行：** 新增 `RetentionC2IntegrationTests` 的 3 项 Swift 控制、真实 SQLite/子进程组合验证、Swift/GRDB resolve、完整 Kit/CLI/Probe/Python/skills 回归、App/iOS 构建、目标 26 CI 与独立增量双审。由 root 在应用候选后串行调度。现有冲突造成的 SyntaxError 不计行为 RED，也未据此宣称测试通过。

原 C5/C2 各自的已验收结果仅作来源；不能替代本组合验证。父 Spec 真机端到端、设备/凭据操作与 #37 字面负例结案均不在本轮证据范围。未 stage、提交、完成合并或更新 PR。

## R3：隔离 shell 夹具依赖修复

任务 `C5-PR45-FIXTURE-R3`，固定起点 `06e83476fe9ed64eaeed0266f46d94d5df5a8bea`。上文为此前候选交接时的历史状态；root 随后已应用精确 checker 补丁并完成合并。

**root 提供的既有实测来源：** 在该提交、macOS 27.0.1 / Xcode 27.3 / iOS SDK 27.3 上，skills 257、Kit 356（Kit 220、Store 136，含新增 3 项集成控制）、CLI 15、Probe 180、回放 9、App 构建、iOS 共享编译、安全与凭据检查通过。两套真实 helper 已构建，RetentionProcessHarness 的 build 回执不计入 Swift 测试数。完整 Python 283 中 3 项失败、0 skip，故该次 auto profile 整体仍为 **FAILED**。这些是 root 的旧提交证据，本轮未重跑，也不是目标 26 CI 结果。

本轮实施者在固定起点独立重跑 `PR46ShellApplicabilityTests`：4 项中 3 项真实失败，均与 retention 查询提前阻断有关；其中 helper 失败控制尚未到达 `pr46-bootstrap`。已有输入故障控制的早期退出不能据此算作 host 守卫证明。

仅测试 setup 作以下修正，生产守卫、shell、`.agents`、manifest/lock 与 Swift 源码均未修改：

1. 将隔离脚本从临时根的 `ci/` 移至正确的 `tools/ci/`，使生产相对路径留在同一个 TemporaryDirectory 内。
2. 原 4 个 CI 文件继续复制，增加真实 `native_package_graph.py`、`prepare_pr46_host.py`，并在隔离 `.agents/skills/koe-delegator/scripts/` 复制真实 `check.py` 和 `preflight.py`，组成当前查询所需的最小模块闭包。正常场景的 bootstrap 不再是仅有注释的假模块。
3. 仍仅隔离 PR46 helper CLI 的原生执行；retention 查询通过授权 Python 运行上述真实源码，直接传递返回值，并记录查询的 0/3/失败结果。Python 子进程禁写字节码缓存。
4. 对 bootstrap 缺失或符号链接的控制，先让真实查询完成，再于后续 host 守卫之前注入故障。原因是同一模块也是 checker 的导入依赖；新增控制明确要求 `PR46_HOST_BOOTSTRAP_REQUIRED`，不能用查询导入失败替代它。
5. 新增 5 项配对控制：无 retention 目标与存在目标的 3/0 分流及 helper 顺序；声明缺少源码/源码缺少声明；查询依赖缺失/损坏；bootstrap 缺失/链接；host 输入不完整/链接。查询故障须在 host 前失败关闭，host 故障须先通过真实查询后到达对应守卫。

**本轮定向 Python 结果：23 项通过，0 failure/error/skip。** 包含原 18 项与新增 5 项；原 18 个测试方法的 AST（包含断言、超时与 skip）与修复前完全一致。检查执行了真实 shell 和 Python 查询，原生工具仍是合成适配器，不是 Swift/helper 构建结果。

本轮没有全量 Python/skills、新 head 原生回归或 CI 结果。root 仍需复验实际树、提交修补、重跑完整 Python/skills 与新 head 目标 26 CI 并双审；能否按冻结源码范围复用旧原生证据由 root 核对。PR #45 保持 Draft 和原 Spec35 目标，整体不得标完整 GREEN。
