# Ticket 43 · 离线组合、性能与平台门禁：盘点与验证

## 结论

离线部分已通过本机测试，全部检查的执行源码是 `b936fb9`；此后只在迁移测试和指纹脚本中加了迁移校验值的比对，并重跑了新增的 7 个测试方法。没有改产品代码。真卡验收 H1 和真实中断 H2 都待验，本票不声称整体通过。

- 共享包 389 + 289 个测试方法、命令行 15 个、Python 测试全部通过；iOS 共享包和 KoeProbe 编译通过。
- 新增的 7 个测试方法单独运行也通过。9 项失败对照全部按预期失败，见下。
- 环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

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

**旧版本怎么生成：** 测试按各版本当时的步骤建库，再比对表结构指纹。指纹由 `tools/ticket43_schema_fingerprints.py` 从引入各版本的历史提交算出，不取自当前代码。四版建表语句至今都没有变。库中存储的迁移校验值也从历史提交算出并比对，所以只改建表语句的缩进也会被发现。旧版数据由当前代码写入；Opus 已核对插入语句和编码方式与历史一致。数据全部是合成的。

## 实测数字

本机单次或两次运行的结果，不是性能承诺。

| 测量 | 耗时 | 峰值内存 |
|---|---|---|
| 1000 条（debug，单独运行）：清单查询 | 约 0.01 秒，上限 10 秒 | 约 58 MB，与下一行同一进程 |
| 1000 条：`prepareSelection` 总耗时 | 约 0.3 秒；与全部测试同时运行时约 0.6 秒 | 同上 |
| 134217728 字节（边界内，release，两次） | 下载并登记约 27 秒；再次选择时核对约 3 秒 | 下载后约 870 MB，结束时约 1000 MB |
| 134217729 字节（边界外，release，两次） | 立即拒绝，没有发出请求，没有留下文件 | 约 11 MB |

边界内的用时和内存包含测量程序自己生成数据的开销，产品代码占多少没有分开测。结果正确，但对大文件偏慢、占内存多，由 #87 处理，不在本票改。

1000 条的行由测试直接写入数据库，每个文件只有约 650 字节，每次选择只核对目标那一个文件。所以这组数字反映的是查询和一个小文件，不能推到大文件。

10 秒预算只约束 `CandidateInventory` 查询，这是产品现有的规则。`prepareSelection` 还会重读完整清单，总耗时只报告，不设通过线。

128 MiB 测量是单独的 release 命令 `RetentionProcessHarness --c8-size-limit-v1 inside|outside`，不进入常规测试，以免拖慢或干扰其他测试。

## 现有 CI 已覆盖的检查

| 工作流 | 检查 |
|---|---|
| `koe-p1.yml` | Python 合同与全部单元测试；macOS 26 上三个包的锁定依赖解析、KoeCLI 构建与合同回放、KoeKit 和 KoeCLI 测试及执行数量核验；iOS 26 共享包编译；命令安全；凭据安全 |
| `koe-delegator.yml` | macOS 26 上的 KoeProbe 测试和原生 App 构建 |
| `koe-timer-diagnostics.yml`、`c1-dependency-probe.yml` | 计时诊断、依赖冷解析，按改动路径触发 |

新增的 7 个测试随现有 KoeKit 测试一起运行，没有新增门禁。

## 失败对照

逐个改坏实现后运行新增测试：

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
| 队列不检查大小上限 | 边界外测量命令以 1 退出 |

## 阅读代码时的发现

- **停队有时间窗口。** 留存结果若在下一条的文件请求发出后才到，队列会停住后续条目，但已发出的这一条可能继续收完。KoeProbe 逐条确认留存后才放行下一条，避开了这个问题；正式 App 也需要这样接线。
- **核对已保存的大文件会整份读入内存。** `LibraryInspectedFile.verifyContent` 最多读入 128 MiB，所以峰值内存会高于文件大小。实测在下载登记结束时峰值已约 870 MB，来自哪一步还没有查明，见 #87。

## 未验证

- 目标 macOS 26 / Swift 6.3.3 CI。
- H1：真实短录音下载、入库、退出重开、识别。
- H2：真实中断，另需 #17 和授权。
