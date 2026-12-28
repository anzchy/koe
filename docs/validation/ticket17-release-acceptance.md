# #17 发布验收汇总

本页只公开聚合验收结论、证据类型和限制。私有原件与逐项回执由发布负责人保留并核验，不公开录音或设备标识、原始日志、凭证、音频及精确性能指标。本文是验收事实整理，不是新增独立审查签字或新二进制实测。

## 当前代码、集成与平台

- 已验运行时代码固定为 [`69b0c5deb777bdcc069198b416ad76f9273027c0`](https://github.com/anzchy/koe/tree/69b0c5deb777bdcc069198b416ad76f9273027c0)。协调方已确认同版软件回归、目标平台 CI 和两份独立代码审查通过。
- 软件实跑包含定向 6 项、诊断 6 项、完整 KoeProbe 180 项、KoeKit 215 项及 KoeCLI 9 例回放；定向测试包含在完整回归中，不重复累计。原生 KoeProbe 验证宿主构建、目标平台 CI 的 3 次运行共 12 个作业及 iOS 26 Simulator 共享包编译通过。
- 真实设备操作在 **macOS 27.0.1** 上完成，构建 SDK 为 **27.3**、部署目标为 **26**。这不代表已经在 macOS 26 上运行真实录音卡；目标平台软件证明与实卡证明分别记录。
- [PR33](https://github.com/anzchy/koe/pull/33) 已按既有授权合入规格分支，[#17](https://github.com/anzchy/koe/issues/17) 已关闭。规格合并提交为 `7eee87af171eca51797154eec740707f2d87210f`，协调方确认其合并时的树与上述代码候选一致，没有新的运行时改动。
- 本轮文档整合起点为 `7f8d68cf3f5ad5e4fb7a8ef6dfe6905b86449523`，纳入最新 master 的文档与术语后，`apps/apple` 树仍与已验代码候选一致。文档变更不构成新二进制或新一轮真卡实测。
- [PR23](https://github.com/anzchy/koe/pull/23) 仍为 Draft，等待最终组合 CI 和两份针对整个 P1 的独立审查；[父票 #10](https://github.com/anzchy/koe/issues/10) 的发布核对尚待收尾。本文不声明父票已关闭或默认主分支已发布。默认主分支合并仍需另行授权。

## #17 逐项验收

下表按[固定 P1 规格第 07 票](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/docs/plans/P1-Swift-Core-Tickets.md#L226-L254)排列。“App 观察”指操作员观察到的原生运行时状态和校验结论，不冒充导出的原始协议或设备标识；“文件复核”指协调方独立检查真实本机文件。

| 条款 | 当前结论 | 证据类型与边界 |
| --- | --- | --- |
| 单独授权可丢弃短样本、正常下载独立基准、原件留存 | 已完成 | 本机授权与 App 操作观察；独立完整基准保留，文件完整性、解码和留存核验通过；未使用唯一长录音做中断试验 |
| 模拟断开、停滞、取消、迟到数据和切换，迟到清单错误不误放行 | 软件验证通过 | 恢复与迟到隔离合成测试；不宣称每类故障均做过真卡操作 |
| 不自动重发，手动重试前核对设备、完整清单和目标 | 已完成 | 代码与合成测试；本轮由操作员明确触发手动重试，原生流程在新发送前重核并从零建立尝试 |
| 真实传输中停止，无残缺正式文件，保留基准并从零重试 | 已完成 | 实际部分接收后停止、暂停及目录事实；重试真实逐字节比较、完整解码和 App 三点留存通过，协调方独立复核文件；其他已完成项保全由多项合成测试覆盖 |
| 立即切换提示、取消确认保持下载、确认后隔离旧流 | 代码与单测通过；真卡 UI **NOT_RUN** | 确认框接线和确定性模型/运行时测试覆盖；原票没有追加独立真卡切换门槛，不将其写成已实机演示 |
| 06 与 07 分开，同轮固定条件每可执行方案至少三次 | A 已完成 **3/3** | 三轮使用同一获准组及固定 Mac/App 配置，各自新输出与真实传输；独立基准、取消和恢复重试均不充数 |
| B/C 先核同卡、隔离、归属、独立计数与留存证据 | 安全退出结论已交付；B/C **NOT_RUN** | B 缺少连续旧流结束与新旧隔离证明，C 缺少独立通道及逐块数据/完成归属证明；不足时在发送优化请求前停止 |
| B/C 单独获权且安全条件成立才测，真实重叠才称并行 | 条件性实测未触发 | 没有发送 B/C 或重叠请求，不把合成重叠、少建连接或多任务排队称为真实并行；Q32 保护保持 |
| 批次确认到最终保存及计划重连结束，共享阶段只计一次 | 本轮计时完成 | 原生完整批次计时及外部单调观察界限分开保存，注明 UI 舍入与观察不确定性；不相加嵌套阶段，不剔除正常建连、认证、清单、落盘或重连 |
| 逐轮原始/剔除后耗时、失败、补轮及安全检查 | 已完成记录 | 原始及调整后口径、排除区间和逐轮记录在私有账本中保留；公开仅报告 A 完成 3/3。历史失败和未执行材料另存，未以重试覆盖原记录 |
| 等价逐条安全检查、中位数及候选采用规则 | A 统计完成；候选比较 **NOT_RUN** | 三轮各自完成下载前、下载后及重连后的原生核对，并独立比较新文件和完整解码；已有私有中位数记录。没有 B/C 合格比较数据，不能声称节省比例或达到采用门槛 |
| 分开交付恢复与性能，记录未测原因和采用建议 | 已交付 | 恢复与性能证据分别归档；B/C 为当前证据不足、在给定条件下不能安全测，不是永久硬件不支持。保持保守 A，不自动启用优化 |

Q26 的候选重验和安全临时件处理继续由既有共享实现及存储测试约束。本轮独立对照副本为验收保留，不把实删副本、持久标题管理或通用去重界面新增为 #17 门槛。

### 共同要求

| 要求 | 当前结论与证据 |
| --- | --- |
| 本机显式凭证、当次范围及禁止破坏性操作 | 原生操作、命令/凭证安全检查和隐私测试覆盖；没有删除、清卡、上传、自动对时或固件操作。凭证只在本机掩码字段输入，不进入公开材料 |
| CI 只用合成材料，53 向量逐项核对 | 9 个列表、36 个下载、8 个 Ogg 向量及连接/认证/分页/时序回归通过；合成容器不作为真实解码证明。本轮新文件另有实际完整解码核验 |
| 离线与实卡、平台及未测范围分开 | 软件目标平台与实际硬件宿主见上表；只支持本轮获准样本与条件，不外推其他固件或长录音 |
| 留存失败或未知仍保留已校验副本 | Q32、未知留存、只读复查和停止后续请求由代码/合成测试覆盖；本轮成功路径由 App 观察与文件复核证实，没有为验收人为删除卡上原件 |

## 父票 #10 对账

| 独立父票条件 | 状态与剩余核对 |
| --- | --- |
| 01–07 七张子票通过并关闭 | #11–#17 已关闭；#17 的条件性优化安全退出结论已交付。P1 仍只是一父七子，不把 P2 工作增加为其前置 |
| Swift 真卡至少六条的完整跨批清单 | 已由 [#15](https://github.com/anzchy/koe/issues/15) 公开验收支持，父票已勾选；不退回“待真机”，不以模拟或 Python 历史替代 |
| 06 一短一长同源 Python/Swift 对照与逐条三点留存 | [#16](https://github.com/anzchy/koe/issues/16) 已关闭，沿用其归档验收。[公开关闭评论](https://github.com/anzchy/koe/issues/16#issuecomment-8095888360)提供所选样本下载、基准文件、解码及留存的公开摘要入口；完整 Q20 私有索引由发布负责人在父票最终门禁另行核对。本次 #17 短样本不替代 #16 长样本，也不从这一公开摘要单独推导全部同源细节 |
| 07 独立真实中断、重连、手动重试与逐字节对照 | 本轮已完成并独立核验；三轮性能没有替代恢复验收 |
| 发布负责人核对证据、平台、依赖与未决项 | 仍待最终 P1 候选对最新 master 的完整 CI、两份独立 whole-P1 审查及证据索引核对。PR23/父票不由子票关闭或本文自动放行 |

## 当前、历史与未执行边界

| 范围 | 标记 |
| --- | --- |
| 独立短样本恢复、完整文件比较/解码、App 留存核对 | 当前已完成，私有原件和协调方独立核验保留 |
| 独立串行 A 三轮及中位数记录 | 当前已完成 3/3；精确指标保留私下，不将 UI 舍入值称为精确射频空口时间 |
| 首次离线设计的“组合待构建 / 真机未执行” | [历史阶段记录](ticket17-recovery-and-performance.md#历史离线阶段记录非当前待办)，不是当前结论；失败、未测和后续通过记录分别保留 |
| 真卡立即切换 UI，以及 #17 的其他固件或长录音条件 | **NOT_RUN**；代码/合成覆盖与实际操作分开。#16 的既有短长对照不因此被否定 |
| 物理系统崩溃、断电及未覆盖运行环境 | **NOT_RUN**；正常取消、断开和进程测试不能外推为这些保证 |
| 30 分钟以上录音 | 按原 Q2 在产品 Spec 2 交付前验收，不增设为本轮 P1 放行条件 |
| PR23 / 默认主分支发布 | 待最终组合门禁与批准，不声明已合并或已发布 |

已测代码和原始硬件证明仍绑定原固定候选及审定产物。仅文档整理不产生新的二进制实测；最终 PR23 头提交须重新绑定 CI 和整体验收。相关运行路径、配置和依赖未变时，可由发布负责人做差异映射引用既有证据，不安排重复真卡操作；有实质变动则另作影响评估与相应授权。

## 固定代码与测试指引

以下为公开代码/合成测试链接，不是私人实验附件：

- [恢复及旧流隔离测试](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeProbe/Tests/ProbeInterruptionRecoveryTests.swift#L243-L350)：`independentBaselineThenPartialFailureRequiresManualFromZeroRetryAndPreservesSavedItems`、`lateListingFailureOnManualRetryCannotProduceCompletionOrAnotherDownload`、`foreignOldWindowEndOnNewEpochFailsClosedAndStillNeedsAnotherManualRetry`。
- [立即切换测试](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeProbe/Tests/ProbeTargetSwitchTests.swift#L137-L216)与[窗口确认框接线](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeProbe/App/KoeProbeApp.swift#L55-L119)：取消确认保当前传输、确认后 drain 旧会话，不自动重下切走项。
- [性能预检与统计测试](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeProbe/Tests/ProbePerformanceExperimentTests.swift#L21-L267)：`defaultsPlanThreeAAndKeepBothUntestedReasons`、`exclusionsAreClippedUnionAndConnectionRecoveryStayInWall`、`threeSuccessfulCompleteRoundsRequiredAndEvenMedianUsesMiddlePair`、`exactEightyPercentOnlySuggestsAndSyntheticDoesNotClaimDeviceAdoption`。
- [Q32 与留存复查测试](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeProbe/Tests/ProbeBatchTests.swift#L145-L221)：`q32AnomalyStopsNextItemAndPreservesBothObservationsAndCopy`、`retentionRecheckReadsOnlyAndRequiresExplicitResume`。
- [安全候选重验与保存测试](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeKit/Tests/KoeKitTests/DownloadStorageTests.swift#L18-L60)、[9 例列表回放](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeKit/Tests/KoeKitTests/ReplayTests.swift#L7-L29)、[下载向量](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeKit/Tests/KoeKitTests/DownloadReceptionTests.swift#L31-L67)和[Ogg 向量](https://github.com/anzchy/koe/blob/69b0c5deb777bdcc069198b416ad76f9273027c0/apps/apple/KoeKit/Tests/KoeKitTests/DownloadOggTests.swift#L1-L21)。

P1 交付共享核心与验证宿主；持久库、播放器、转录及正式三栏产品界面不因本摘要而被宣布交付。
