# Ticket 43 · 离线组合、性能与平台门禁：盘点与验证

## 结论

与前置票合并后，离线部分在 `169f349` 上通过了全部本机检查。#68 改变了超限录音的清单规则，本票因此改了边界外的测量命令，并新增 1 个测试方法。没有改产品代码。真卡验收 H1 和真实中断 H2 都待验，本票不声称整体通过。

- 共享包 407 + 299、命令行 15、App 233、Python 690 个测试全部通过。iOS 共享包、KoeProbe、App 的 Release 和 Debug 都能编译。KoeProbe 的测试没有在本机运行，由目标 CI 运行。
- 失败对照和实测在较早的 `3b57510` 上完成，没有重跑。它与 `169f349` 只差 #90（清单提前结束）自己的改动，包括 23 个共享包测试；本票的测试和测量命令用模拟清单，不经过 #90 改的蓝牙代码。它们会经过 #90 也改过的 `RecordingListing`，但那里只是给请求多传了两个提前结束用的字段，模拟清单不读这些字段，所以结果不受影响。
- 失败对照全部按预期失败，见下。
- 环境是 macOS 27.0.1、Swift 6.4.4。本机结果不代替目标 macOS 26 CI。

## 盘点：A1–A7

“已证明”指仓库已有的测试。它们随共享包整套测试在 `169f349` 上一起通过。

| 项 | 现有测试 | 已证明到什么程度 | 本票补什么 |
|---|---|---|---|
| A1 登记、退出、重开 | `StoreProcessTests`、`CLIPublicStoreWorkflowTests`、`C3OwnedCoreTests` | 新进程找到同一 ID 和摘要；第二个打开者被拒；错误根目录不建空库 | 与下载、重试、修复连成一条路径 |
| A2 交接各步骤中断 | `DownloadProducerCrashTests`、`DownloadManagedHandoffTests`、`LocalRepairProcessTests` | 各步骤强退或取消后不丢文件、不重复登记 | 无，不重复逐点测试 |
| A3 去重、替代、标题 | `C3OwnedCoreTests`、`C3RevalidationTests`、`C3CandidateInventoryTests` | 同源同内容保留 ID 和标题；旧件缺失或损坏时建立替代关系 | 同一录音先去重、再丢文件、再修复，标题不变 |
| A4 中断后手动重试 | `C4ProcessRecoveryTests`、`C4ColdAuthorizationProcessTests`、`C4RetryAuthorizationTests`、`C4HotRetryRecoveryTests` | 重开后零请求；重新授权后才从零下载 | 重试之后继续去重和修复 |
| A5 留存状态 | `RetentionObservationProcessTests`、`RetentionC2IntegrationTests`、KoeProbe `ProbeBatchTests`、`DownloadQueueOrderingTests` | 五种结果重开后含义不变；停队只在没有任务历史时测过 | 留存异常 → 停队 → 进程退出 → 重开，带真实任务历史 |
| A6 空间、权限、目录故障 | `StorageFaultStageTests`、`StorageFaultAllowanceTests`、`C6RecoveryCompositionTests`、`C6CleanupKillTests` | 各阶段故障都保留完整副本，修复后可重查 | 无 |
| A7 迁移、备份、损坏 | `C7UpgradeBackupTests`、`C7ProcessKillTests`、`C7DamageRecoveryTests`、`C7ProductionWiringTests`、`C4MigrationActivationTests` | 单次升级、失败回退、未来版本、损坏恢复 | 从第 1 版逐级升到第 4 版，以及从各旧版直接升级 |

## 盘点：票面其余各项

| 项 | 现状 | 本票补什么 |
|---|---|---|
| 1000 条候选 | `C3RevalidationTests` 有 1000 条无关副本和严格检查中取消，但没有经过 `prepareSelection`、默认预算，也没有测耗时和内存 | 端到端实测和取消 |
| 128 MiB 边界 | `DownloadStorageTests` 和 `ListingResourceTests` 只检查大小数字；真实字节最多测到 1 MiB。`ListingOversizedTests`（#68）证明超限录音可列出、不可选择，但不经过录音库 | 边界内外各一次的独立测量命令；清单含超限录音时，其他录音经录音库下载并登记 |
| 平台门禁 | 已齐全，见下 | 无 |
| H1 真卡、H2 真实中断 | 未做 | 待验 |

## 新增测试

| 测试 | 证明什么 |
|---|---|
| `killedDownloadIsReopenedRetriedDeduplicatedAndRepairedUnderTheSameTitle` | KoeCLI 建库；子进程保存第一条并改标题，第二条收到一半时被强杀；重开后静止；手动重试第二条；强制重下第一条只留一份；文件丢失后重新下载修复。ID 和标题不变，KoeCLI 与系统 `sqlite3` 结果一致 |
| `cardCheckFailureStopsTheQueueBeforeTheNextRequestAndSurvivesReopening` | 卡上留存未知、异常各一次：第二条没有发出文件请求，第三条仍在等待，完整副本、标题和留存结果重开后仍在 |
| `everyVersionUpgradesInOrderAndKeepsTheDataWrittenByEarlierVersions` | 第 1 → 2 → 3 → 4 版，每级都写入当时的真实数据，每级有一个可用备份，最后全部读得出 |
| `anyOldVersionReachesTheCurrentOneDirectly` | 第 1、2、3 版各自直接升到当前版本，结构与逐级升级相同 |
| `thousandCandidatesReachPrepareSelectionWithinTheDefaultLimit` | 1000 条真实记录和文件，默认配置：每窗 5 条、查询时限 10 秒 |
| `cancellingInsideTheLibraryCheckGivesNoSelectionAndTheLibraryStaysUsable` | 在真实文件检查中取消，不产生选择；重新读取清单后可以继续 |
| `oversizedRecordingIsRefusedWhileTheOthersDownloadAndRegister` | 清单的三条录音中有一条超限：选择它被拒，强制下载也被拒，直接交给队列同样被拒；另外两条经过 `DownloadRegistrationPolicy` 的清单核对后下载并登记；超限的那条没有发出请求 |

另有 `childProcessEntry`，只是子进程入口。合计新增 8 个测试方法。

**旧版本怎么生成：** 测试按各版本当时的步骤建库，再比对表结构指纹。指纹由 `tools/ticket43_schema_fingerprints.py` 从引入各版本的历史提交算出，不取自当前代码。四版建表语句至今都没有变。库中存储的迁移校验值也从历史提交算出并比对，所以只改建表语句的缩进也会被发现。旧版数据由当前代码写入；插入语句和编码方式已对照历史提交核对，与当时一致。数据全部是合成的。

## 实测数字

以下是 `3b57510` 在本机运行两次的结果，不是性能承诺。

| 测量 | 耗时 | 峰值内存 |
|---|---|---|
| 1000 条（debug，单独运行）：`CandidateInventory` 查询 | 0.010–0.012 秒，上限 10 秒 | 58 MB，与下一行同一进程 |
| 1000 条：`prepareSelection` 总耗时 | 0.27–0.28 秒 | 同上 |
| 134217728 字节（边界内，release） | 下载并登记：28.4 秒；再次选择时核对：3.0–3.1 秒 | 下载后：869–870 MB；结束时：1003–1004 MB |
| 134217729 字节（边界外，release） | 选择和入队都被拒，零请求、零文件；没有单独计时 | 11.4–11.5 MB |

1000 条的测试随整套测试一起运行时，查询用 0.02–0.03 秒，`prepareSelection` 用 0.44–0.60 秒。

边界内的用时和内存包含测量程序自己生成数据的开销，产品代码占多少没有分开测。大文件偏慢、占内存多的问题由 #87 处理，不在本票改。

1000 条的行由测试直接写入数据库，每个文件只有约 650 字节，每次选择只核对目标那一个文件。所以这组数字反映的是查询和一个小文件，不能推到大文件。

10 秒预算只约束 `CandidateInventory` 查询，这是产品现有的规则。`prepareSelection` 还会重读完整清单，总耗时只报告，不设通过线。

128 MiB 测量是单独的 release 命令 `RetentionProcessHarness --c8-size-limit-v1 inside|outside`，不进入常规测试，以免拖慢或干扰其他测试。

### 边界外的录音在哪里被拒

从 #68 起，超限录音会列在清单里，清单仍可用，其他录音不受影响。`outside` 先确认清单可用（`list`），再分别检查三处：

| 检查项 | 要求 | 由哪里保证 |
|---|---|---|
| `selection` | 选择被拒，原因是 `exceedsFileLimit` | `RecordingListing.selectionIntent` |
| `queue` | 绕过选择、直接入队也被拒，原因是 `invalidSize` | `DownloadQueue.enqueue` |
| `traffic` | 没有发出请求，没有留下文件 | 前两处拒绝的结果；队列若放行，命令会真的启动它再计数 |

命令输出一行 JSON。`brokenChecks` 列出所有失守的检查项，`selectionRefusal` 和 `queueRefusal` 记录实际的拒绝原因；没有被拒时不输出对应字段。`brokenChecks` 为空时以 0 退出，否则以 1 退出。拒绝原因不对也算失守。

## 现有 CI 已覆盖的检查

| 工作流 | 检查 |
|---|---|
| `koe-p1.yml` | Python 合同与全部单元测试；macOS 26 上四个包的锁定依赖解析、KoeCLI 构建与合同回放、KoeKit、KoeCLI 和 KoeApp 测试及执行数量核验；iOS 26 共享包编译；命令安全；凭据安全 |
| `koe-delegator.yml` | macOS 26 上的 KoeProbe 测试和原生 App 构建 |
| `koe-timer-diagnostics.yml`、`c1-dependency-probe.yml` | 计时诊断、依赖冷解析，按改动路径触发 |

新增的 8 个测试随现有 KoeKit 测试一起运行，没有新增门禁。128 MiB 测量命令不在 CI 中运行，改动清单或队列的大小规则后要手动重跑。

## 失败对照

在 `3b57510` 上逐个改坏实现后运行新增测试，8 项都按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 留存异常不停队 | `cardCheckFailureStopsTheQueueBeforeTheNextRequestAndSurvivesReopening` |
| 认不出相同内容 | `killedDownloadIsReopenedRetriedDeduplicatedAndRepairedUnderTheSameTitle` |
| 保存标题时丢失内容 | 上面两个 |
| 缺失的文件算作已保存 | 完整路径测试和 1000 条测试 |
| 第 1 版表结构与历史不同 | 两个迁移测试 |
| 第 2 版建表语句只改了空格 | 两个迁移测试和两个组合测试。组合测试失败在调用 KoeCLI 时；当时没有重新构建 KoeCLI，推测是旧 KoeCLI 拒绝打开校验值不符的库 |
| 默认查询时限改为 20 秒 | `thousandCandidatesReachPrepareSelectionWithinTheDefaultLimit` |
| 取消报告成查询失败 | `cancellingInsideTheLibraryCheckGivesNoSelectionAndTheLibraryStaysUsable` |

下面几项针对超限录音，结果都与表中一致：

| 改坏的规则 | 新测试 `oversizedRecordingIsRefused…` | `outside` 命令 |
|---|---|---|
| 选择时不检查大小上限 | 失败 | 以 1 退出，`brokenChecks` 为 `selection` |
| 队列入口不检查大小上限 | 失败 | 以 1 退出，`brokenChecks` 为 `queue` |
| 队列的三层大小检查全部去掉 | 不单独运行 | 以 1 退出，`brokenChecks` 为 `queue`、`traffic` |
| 清单恢复为拒绝超限的行 | 不单独运行 | 以 1 退出，`brokenChecks` 为 `list` |
| 下载前核对用严格规则读整份清单 | 失败 | 不涉及 |

## 阅读代码时的发现

- **停队有时间窗口。** 留存结果若在下一条的文件请求发出后才到，队列会停住后续条目，但已发出的这一条可能继续收完。KoeProbe 逐条确认留存后才放行下一条，避开了这个问题；正式 App 也需要这样接线。
- **核对已保存的大文件会整份读入内存。** `LibraryInspectedFile.verifyContent` 最多读入 128 MiB，所以峰值内存会高于文件大小。实测显示，下载登记结束时峰值已远高于文件大小，来自哪一步还没有查明，见 #87。

## 未验证

- 目标 macOS 26 / Swift 6.3.3 CI。
- H1：真实短录音下载、入库、退出重开、识别。
- H2：真实中断，另需 #17 和授权。
