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
