# Ticket 43 · 离线组合、性能与平台门禁：盘点与验证

## 结论

**新增测试尚未编译或运行**，目前只通过语法检查，实测数字待补。没有改产品代码。真卡验收 H1 和真实中断 H2 都待验，本票不声称整体通过。

## 盘点：A1–A7

“已证明”指仓库已有的测试。本票没有重新运行它们。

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
| 128 MiB 边界 | `DownloadStorageTests` 和 `ListingResourceTests` 只检查大小数字；真实字节最多测到 1 MiB | 边界内外各一次的独立测量命令 |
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

另有 `childProcessEntry`，只是子进程入口。合计新增 7 个测试方法。

**旧版本怎么生成：** 测试按各版本当时的步骤建库，再比对表结构指纹。指纹由 `tools/ticket43_schema_fingerprints.py` 从引入各版本的历史提交算出，不取自当前代码。四版建表语句至今都没有变。数据全部是合成的。

## 实测数字（待补）

| 测量 | 耗时 | 峰值内存 |
|---|---|---|
| 1000 条：清单查询、`prepareSelection` 总耗时 | 待实跑 | 待实跑 |
| 134217728 字节（边界内） | 待实跑 | 待实跑 |
| 134217729 字节（边界外） | 待实跑 | 待实跑 |

10 秒预算只约束 `CandidateInventory` 查询，这是产品现有的规则。`prepareSelection` 还会重读完整清单，总耗时只报告，不设通过线。

128 MiB 测量是单独的 release 命令 `RetentionProcessHarness --c8-size-limit-v1 inside|outside`，不进入常规测试，以免拖慢或干扰其他测试。

## 现有 CI 已覆盖的检查

| 工作流 | 检查 |
|---|---|
| `koe-p1.yml` | Python 合同与全部单元测试；macOS 26 上三个包的锁定依赖解析、KoeCLI 构建与合同回放、KoeKit 和 KoeCLI 测试及执行数量核验；iOS 26 共享包编译；命令安全；凭据安全 |
| `koe-delegator.yml` | macOS 26 上的 KoeProbe 测试和原生 App 构建 |
| `koe-timer-diagnostics.yml`、`c1-dependency-probe.yml` | 计时诊断、依赖冷解析，按改动路径触发 |

新增的 7 个测试随现有 KoeKit 测试一起运行，没有新增门禁。

## 阅读代码时的发现

- **停队有时间窗口。** 留存结果若在下一条的文件请求发出后才到，队列会停住后续条目，但已发出的这一条可能继续收完。KoeProbe 逐条确认留存后才放行下一条，避开了这个问题；正式 App 也需要这样接线。
- **核对已保存的大文件会整份读入内存。** `LibraryInspectedFile.verifyContent` 最多读入 128 MiB，所以峰值内存会高于文件大小。下载接收阶段没有这个问题。

## 未验证

- 新增测试的编译和运行，包括 Swift 6.3.3 目标 CI。
- H1：真实短录音下载、入库、退出重开、识别。
- H2：真实中断，另需 #17 和授权。
