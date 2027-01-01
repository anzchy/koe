# C4：持久任务恢复，phase 1 构建检查点

## 当前状态：独立审核整改，本机验证通过，待复审与目标 CI

**执行源码 `d1ec01253aa4f968ec32cc542add6fa469321c9d`，已吸收 master `467b5ad80dc1329669070bbf97a74daf7be93c3b`（含 #63 的测试执行器和 C6）。Root 实际执行 Kit 与 Store 598、CLI 15，共 613 个方法，零失败、错误或跳过；执行身份与清单逐项相等。** 此后的提交只更新本文。以下整改在 `fab69cb`，吸收前单独验证为 570 个方法通过。

- 已登记条目：条目内任一尝试已登记、已保存、已发布或证据不足时，指定重试对象的清单不再放行该条目的任何旧尝试；同时核对 C2 意图的来源与条目一致。
- 更早的尝试：冷、热重试在授权时和首检查点写入前，都重新核对同条目的全部更早尝试。选择之后 part 被移走或发布，即拒绝启动，不发请求。
- 先对账再重试：`reconcile()` 之后，没有 receipt 的中断条目仍可由用户重新核对后从零重试。原“已知边界二”由此解决。没有 receipt 的 `savedPendingRegistration` 仍为未知，C3 默认入口仍然阻断。
- 断言更新：两处由本票新增的断言原先把没有 receipt 的 `pendingReview` 判为未知，与“启动先本地对账，之后允许手动重新核对并从零重试”冲突，已改为“无 receipt”；同处的 `savedPendingRegistration` 断言不变。
- 保留的边界：重试成功后，旧操作仍是未结案状态，默认清单会继续要求本地复核，而不是报告已有副本。这是 C3 既有断言固定的行为。
- 失败对照：只加回归测试、不加修正时，49 个定向方法中恰好 7 个按预期失败；加上修正后 147 个定向方法全部通过。
- iOS 模拟器的 KoeTestSupport 与 KoeStore、KoeProbe 编译通过；Python 662 项、合同、凭据检查和依赖锁通过。环境为 macOS 27.0.1、Swift 6.4.4，不是目标 macOS 26 的证据。
- 吸收 #63 时只改测试：15 个套件在测试自己的线程上运行，两处 SQLite 读取移出测试线程，12 个等待函数逐个登记。断言与时限不变。
- 吸收 C6 时只有等待守卫的登记列表发生文本冲突，两边共 15 条登记全部保留。
- 已解决：热重试在首检查点前被拒后，同一进程内曾不能再次重试。#76 已修正，见 [ticket76-hot-retry-recovery.md](ticket76-hot-retry-recovery.md)。
- 待完成：当前提交的目标 26 CI、独立复审和最终门禁。

## 上一检查点：吸收 C3 后的组合验证（`1dcbdde`）

**该检查点基于 `2444ca482a0df1c96c5480acbb0210788738c150`，已吸收 master `00f7a0ca68bb904710218252ea98f07f0b0f611a`（含 C3 持久候选）。Root 对该检查点的源码实际执行 Kit 240、Store 309、CLI 15，共 564 个方法，零失败、错误或跳过；执行身份与源码清单逐项相等。**

- 组合缺口：接上 C3 的真实清单后，旧尝试留下的完整未发布 part 会让清单要求本地复核，用户的显式重试因此无法开始。原有重试测试都使用固定空清单，没有覆盖这个组合。
- 失败对照：合并后的源码先通过 137 个定向方法。只加回归测试时，18 个方法中恰好 3 个新方法失败，都停在选择被拒绝；安全对照和其余方法通过。
- 修正：`LibraryCandidateInventory` 增加指定重试对象的构造入口。只放行该任务条目自己的、且 C2 当场证明仍未发布的旧尝试；证据不足、其他条目、其他批次和外来 receipt 仍然阻断。C3 默认入口与既有断言不变。修正后 141 个定向方法全部通过。
- iOS 模拟器的 KoeTestSupport 与 KoeStore、KoeProbe 编译通过；Python 601 项、合同、凭据检查和依赖锁通过。环境为 macOS 27.0.1、Swift 6.4.4，不是目标 macOS 26 的证据。
- 该检查点的两条已知边界见上节：边界一保留，边界二已整改。

## 历史：冷启动候选与完整验证（检查点 `961eb546`）

**执行源码 `961eb546fa50aeba526c88eaf97d5c141d2bded4`：Root 实际 Kit 229 / Store 278 / CLI 15，共 522 个独立方法，零失败、错误或跳过。原 Kit/Store 492 身份保留，新增 15 个独立方法；其中子进程 4 方法有 8 个参数分支，不能把参数调用与方法数混加为 526。**

- 严格 Swift 6 编译及当前 CLI / Retention helper、真实源绑定 PR46Host 已构建核验；Python/Swift 凭据与三份生产依赖锁通过。全部父命令确认零残留、零额外强制清理。
- 新 runtime 11、cold process 4、原 warm 10、canonical / 旧 cold fact 21 均实际通过，是完整回归的子集，不重复计数。waiting / receiving / publishing 三个真实 producer 被 kill/reap 后，新消费者进程经 fresh Session / 完整清单 / P1 live verifier / 实际 cold 入口从零字节完成并登记；旧 attempt、旧文件和其他 item 历史保持。
- commitUnknown / commitReturnLost / registered 三分支拒绝默认重试，缺少新授权只读 history，live verification 拒绝时不开始下载；所有 8 个参数分支已在实际子进程控制中执行。SIGKILL 不等于物理掉电，合成输入不代替真卡。
- 实际 adapter 在首个持久动作前取得 canonical runtime activity/call；Queue 永久封口后才通知退休；调用丢失、显式 wrapper 漏转发、旧 token / ack 等由负控保持保守。TaskLocal route 仅承载实际调用的退休通知，canonical A 仍是资源权威；其语义与完整代码范围须独立审查。
- 旧记录本身不恢复 session、凭据、流、强制下载授权或时钟原点。first connecting 同一库 actor turn 新查 canonical C2 按 attempt 事实并原子写新 ordinal 的零字节检查点。
- 本机 macOS 27.0.1 / Swift 6.4.4。当前固定 PR 的目标 macOS 26 / iOS 26 CI、完整 Opus/Agy 代码审查与最终策略门禁仍待完成；暂不标 Ready 或关票。基础测试时序修复独立见 #60 / PR #62。
- 此后提交仅刷新本文；上述编译输入、测试与运行源码逐文件相同。

## 历史阶段与交接记录

下方保留历史的未实现、未编译、未运行状态；当前候选和 Root 已执行范围以上方为准。

本轮已授权实现 #39，工作名 Spec11 对应父票 #35。本文件记录首个契约／探针检查点，不宣称 C4 完成或任何未执行用例通过。

## 危险序列与独立预期

| 最短危险序列 | 独立预期与后续真实行为入口 |
| --- | --- |
| 请求先发出，attempt 意图尚未持久化即退出 | 必须先确认 journal 持久写入，再允许现有队列调用 C2 begin／verify／source.begin；写失败时发送数为零。 |
| journal 写入挂起时取消，旧确认随后返回 | 每次 await 后复核当前 attempt／控制代次；取消后不因迟到确认启动请求。 |
| 等待／连接／接收／校验／发布中退出 | 新进程从真实库读取顺序、条目和历史，零卡请求；历史进度不是可续传偏移。 |
| C2 已提交而返回丢失，随后取消或退出 | 按 C2 operation 事实对账；不得报“取消且无副本”，不得新请求来猜提交结果。 |
| 完整未发布 part 已查明，用户重新核验并授权 | 新 attempt、独立路径、有效字节从零；旧 part 与历史保留，不自动发布或清理。未知证据不能冒充已查明。 |
| 旧 attempt 消息晚于新 attempt | current pointer、attempt 及事件顺序绑定保持隔离；其他完成副本、ID 和标题不被改写。 |
| 不同进程的单调时钟原点不同 | 以持久顺序和进程代次区分历史；不跨进程相减单调时间。 |

上述完整行为均待队列／公开存储入口接线和实际子进程验证。本阶段先提供最小生命周期值协议及 sequence-free DDL；Root 真实编译后才能进入消费阶段。

## 首阶段边界

- `DownloadLifecycleJournal` 只接收无 session、密钥、流和授权能力的值；C2 的注册观察沿用原有 acknowledgement 类型。阶段只是观察，不另造保存／取消权威。
- 队列和 `DownloadInterfaces.swift` 暂不改动。既有 nil 路径、取消、完成与资源释放代码保持原字节；没有提前宣称 journal 已阻止发送。
- C4 提供独立 DDL 定义和接受 Root 指定序号的 migration factory，不预约序号，不自行登记到中央 catalog。
- 隔离 SQLite 测试显式标为 SQL 探针：使用真实临时数据库检验顺序、attempt／checkpoint 关联、约束和回滚；不等同公开 `KoeLibrary` 迁移、恢复或队列端到端通过。
- 不新增 helper、Package、CI 或 main router。真实进程重开后续优先复用现有 host，由唯一作者按 Root 检查点接入。

## 共享接入的已知兼容点

`LibraryDatabase.swift`、Package 和既有 host main 由 C3 本轮唯一作者持有。C4 仅提交具体 DDL／签名和 BaseSHA 请求，不在本树改共享副本。

现有 C5 测试精确核对其公开 prepare 后的 C1／C2／C5 catalog。直接让该入口无条件安装所有后继 migration 会影响冻结断言。Root 须让唯一 owner 明确实际激活边界，或提出有证据的兼容更新；不能删除断言或隐藏未登记 schema 来求绿。

启动对账和已查明未发布 part 的新尝试仍只消费 C2 事实。现有 `pendingReview` 并不独自证明未发布，跨进程也不能恢复旧 permit；所需只读事实接入另附共享请求，未编译前不消费。

## 首轮交付时验证状态（历史）

Swift 编译、契约测试、真实 SQLite 探针、真实子进程、完整回归、目标平台 CI 和硬件均为 **NOT_RUN**。Root 为本轮 build executor；本机已知非目标平台信息来自 Root，不替代目标 26 证据。

本阶段未产生可声称的行为 RED／GREEN。Root 应先在实际工程编译契约和 DDL，再运行探针对照；编译、导入、零匹配或超时错误不得当作行为 RED。通过后由新续轮接公开存储、nil-default 队列 journal 及七阶段恢复矩阵。

所有测试材料须隔离合成；不使用私人库、录音或设备。H1／真实中断与 #17 的设备范围仍需独立授权。

## Root 合同回执补记

Root 已在真实工程编译 KoeDownload／KoeStore，并实际运行 5 个合同方法、4 个真实 SQLite 探针方法，全部通过。另有 9 个既有 nil 兼容方法通过，其中一个参数化方法实际执行两个 case；失败、错误、跳过均为零，锁文件不变。

实际平台为 OS27.0.1／Xcode27.3／Swift6.4.4；目标26验收仍未运行。这些回执只证明合同／隔离 SQL 探针与所选旧兼容控制，中央 schema 未激活、公开持久历史尚未接入，不能称 C4 完成。

## Queue 行为 RED 检查点 R2（交付时历史）

本轮只给真实 `DownloadQueue` 增加默认 nil 的 `lifecycleJournal` 注入与持有字段，尚不调用 recorder，也不实现日志屏障。`DownloadInterfaces.swift`、合同／DDL、旧测试和共享文件均不改。

新增四个 Queue 方法：确认先于 adapter verify／begin；journal 挂起时取消；journal 失败不请求／不保存／不继续批次；nil 正常严格保存字节控制。三项新行为预期在当前未接线实现上失败，nil 正控预期通过；本轮实际 RED 构建仍为 **NOT_RUN**，失败方法和断言事件以 Root 后续真实回执为准。

同步使用受控 Continuation／AsyncStream。测试等待 journal 或 adapter 的首个真实边界，因此未接线会到达 adapter 并产生断言，不靠等待一个永不触发的 journal 超时。取消通过既有同步观察点确认已进入队列 actor；失败用真实队列的 settled 观察点固定清理顺序，不用 sleep／轮询猜测。缺少报告、零匹配或执行 watchdog 超时仍是无效测试／执行错误，不能算行为 RED。

Recorder 是内存 acknowledgement gate，只证明 Queue 调用边界。后续仍须真实公开 Store、实际登记迁移和独立进程恢复。Root 已记录的 catalog 激活、C5 精确断言兼容与 C2 只读事实请求仍待唯一作者检查点，不在本轮插写或另造 receipt／取消解释器。

## Root 真实 Queue RED 回执

Root 已在实际 Queue 编译成功后执行 R2：4 个新方法中，3 个预期行为失败、1 个 nil 严格保存正控通过，共 14 个断言 issue，错误／跳过均零，无执行 watchdog 超时。失败事实为请求早于 journal 确认、取消前已经 verify、journal 失败仍保存并计划继续，不是 missing API、缺表或配置错误。

18 个冻结合同／SQL／nil 控制全部通过，既有参数化方法实际两个 case，锁不变。实际 OS27.0.1／Xcode27.3／Swift6.4.4；仍不是目标26验收。

## R3 最小 GREEN 候选（未实际运行）

仅修改 Queue 生产代码。在 C2 begin 和 source 请求之前，为真实 item／attempt 构造初始 checkpoint 并等待 journal 确认；初始字节为零，观察 epoch 是队列局部身份，不是时钟或重试授权。

journal 挂起前后以及后续起步 await 返回时，重新核对 active／attempt／starting、控制 epoch／lease、原请求和取消／失效状态。迟到回调不能清除替代 owner 的起步标志或触发发送。journal 创建／写入异常映射到原受控 storageFailure 失败路径；C2 保存、未知提交、取消和释放权威不另造，也不改旧事实。

nil 分支不生成观察 epoch、不调用 journal、不增加 await；旧 P1／C2 分支的状态、时序和资源释放流程保留。原 R2 四方法及 18 控制代码逐字冻结。本轮实际 GREEN 编译／运行均为 **NOT_RUN**，等待 Root 在固定源码上构建和反馈。

本候选只接初始确认屏障。完整阶段历史、SQLite 提交／公开 Store、真实重开、新授权和 managed C2 组合仍是后续必验；内存 recorder 通过不能代替它们。共享 artifact 待 Root 在本轮冻结后协调唯一作者接入，未在本树提前应用。

## Root R3 与共享接入 R4 回执

Root 已实际运行原 4 个 Queue 方法及 18 个冻结控制，全部通过；之后在停写检查点接入唯一共享作者的 catalog／localReview 补丁。真实 Store、既有 RetentionProcessHarness 和 CLI 构建成功，27 个选中 C5／C2／SQL／Queue 控制通过，失败、错误、跳过均零，锁不变。平台仍为 OS27.0.1／Xcode27.3／Swift6.4.4，目标 26 尚未运行。

该共享检查点只证明编译与旧控制兼容。它不等于新增公开迁移／localReview 行为已验收，更不是完整持久历史通过。

## R4 公开 prepare 与只读事实候选（待 Root 实跑）

新增 `TaskJournalStore.prepare()`，持有 `KoeLibrary`，仅通过库内验证边界调用共享的 `ensureTaskJournalMigrations()`。不复制 DDL、不导出数据库连接或文件描述符，不提供尚未实现的 record／history／query。普通 open 和未启用 C4 的 C5 prepare 不因此安装 C4。

新增 6 个 `C4MigrationActivationTests` 方法与 4 个 `C4LocalReviewTests` 方法。测试通过真实公开 Store 入口安装迁移、提交 C2 事实和查询 localReview；隔离 SQLite 仅用于独立检查与精确故障注入，不充当生产安装入口。

迁移控制覆盖显式激活与幂等、关闭重开及旧记录／字节／C2／C5 保留、字段与 CHECK／checksum／owner／声明漂移、未来版本与孤立表／登记、真实 trigger 阻断 applied-row 后原子回滚，以及关闭库拒绝隐式重开。回滚比较逻辑文件字节与结构，不要求 SQLite 回滚抹去文件修改时间。

localReview 控制覆盖严格 receipt 和原 inode part、无 receipt／缺失／替换／同名 target／额外别名／内容漂移、已登记与已保存事实优先，以及真实关闭重开后的只读观察。查询前后比较库中所有普通文件的名称、字节、inode、链接数、权限和修改时间，并比较事件；包含 mainDB 中的 state／recovered 字节。复用 C2 公开 producer 和既有合成 fixture，不新增 receipt 解析器。nil 仍表示未取得肯定事实，不能解释成无副本、可发送、可删除或新授权。

上述 10 个新方法的编译和行为运行均为 **NOT_RUN**，由 Root 在固定源码实际执行并检查非空 SwiftTesting XML。现有正确共享路径直接补独立正负回归，本轮没有声称新的行为 RED 或 GREEN。Queue／合同、既有测试、共享实现、Package 和锁保持冻结。

后续仍需公开批次／attempt／history SQL、Queue durable recorder、七阶段真实进程退出重开、明确新授权从零、迟到旧消息隔离，以及 C2 取消／未知提交组合。内存 recorder、迁移或 point-in-time 事实均不能替代这些验收。完整回归、目标 26 CI、双审及设备范围尚未执行；本轮不授权设备、最终合入或关票。

## R5 核心合同与独立预期（实现前冻结）

Root 已在 R4 实际树运行 10 个公开方法与 41 个去重旧控制，全部通过，失败／错误／跳过为零，锁不变。该回执只证明 prepare／localReview 及旧控制，未证明历史核心；平台仍为非目标 OS27.0.1／Xcode27.3／Swift6.4.4。

本轮 Store 核心先固定以下值合同：来源仅从既有 `ListingSelection` 提取完整清单已绑定的 serial／名称／归一化时间／字节；不持久化清单序号、session、密钥、流或授权。稳定 ItemID 与运行时 Queue item UUID 由非 Codable binding 显式对应，不能靠 UUID 碰巧相等。processEpoch 仅比较身份，不进行时间运算；historicalMode 只作历史值。

| 最短危险序列 | 独立预期 |
| --- | --- |
| 第二条写入被真实 SQLite trigger 阻断 | 批次与两条项目全部回滚；撤销故障后公开入口按输入顺序保存两条。 |
| 新 attempt 插入后更新 current pointer 被 trigger 阻断 | ordinal、attempt、初始 checkpoint 与 pointer 一起回滚；旧历史逐字保留。 |
| 旧 attempt 有部分字节，终止后明确记录新尝试 | 新 ordinal 加一、初始 checkpoint 为零；旧字节与其他项目历史不改写。 |
| 旧 binding 迟到、错 item／epoch、重复或跳号／倒退字节 | 事务拒绝，当前 pointer 和 checkpoint 行数不变。 |
| 本地历史 failure 晚于 C2 登记／保存事实 | 历史 issue 可以保留，但公开投影优先引用真实 C2 结果，不报告无副本。 |
| 退出重开后读取历史 | 仅只读投影与 requiresRecheck／unknown；不恢复 binding、不触发请求或补发布。 |

本轮先实现 batch 内 position 顺序、独立 attempt／checkpoint 事务和按 BatchID 的只读历史；不提供跨 batch 全局时间线。初始 attempt 在同一事务保存 sequence 1、waiting、零字节。后续 durable adapter 须显式处理该初始行与 Queue sequence 的映射，本轮尚不消费。新尝试只接受显式 fresh seed 与 expected-current 比较；它是日志写入边界，不是重核或授权服务。带 C2 operation 的旧尝试暂不允许由此入口替换，必须留待严格 terminal-owner／operation+attempt／localReview 消费者接入，不能据 nil 或旧 mode 解除 blocker。

以上新合同和预期尚未编译／运行，均为 NOT_RUN；本轮不提前接 durable adapter 或修改 Queue。

## R5 Store 核心候选（待 Root 实际构建）

已在自有文件实现 `createBatch`、`startAttempt`、`record` 与 `history`。写入只使用既有 `KoeLibrary` actor 和 `LibraryDatabase.validatedWrite` 的真实事务，读取使用 validatedRead；不创建另一数据库、不复制 DDL、不自动安装 schema。batch 相同顺序／主体可幂等重记，冲突顺序拒绝；attempt、零 checkpoint 与 current pointer 原子保存，后续 checkpoint 要求连续 sequence、同 epoch／主体／目标及不倒退字节，terminal 以后拒绝追加。

C2 operation 仅在公开 resolution 确认 operation+attempt 后绑定；登记 recordingID 仅引用真实 C2 结果。历史中的 failure 不覆盖 C2 registered／savedPendingRegistration；没有 receipt 或没有查到事实不推导无副本。journal snapshot 与随后只读 C2 查询分别是 point-in-time 观察，不包装成跨 await 的原子授权收据。调用者不能从 history 重建非 Codable live binding；mode 不恢复强制重下权限。

新增 `C4TaskJournalHistoryTests` 12 方法，先写独立预期及测试，再落实现；包括真实 SQLite trigger 事务故障、关闭重开、旧 attempt／错主体／epoch／目标／重复／跳号／倒退字节拒绝、真实 C2 已登记与已保存正控、缺失／错 attempt 的 C2 负控、14 种封闭 issue 的 SQL 往返及 source／ID 复用反例。独立子进程只读真实 SQLite 行，是跨进程可见性的辅助控制；它不等同另一进程通过公开 history API 重开，后者仍需唯一共享作者接入既有 helper。

本轮没有运行 Swift，也没有有效行为 RED／GREEN 回执，12 方法的执行数、失败／错误／跳过均为 **NOT_RUN**。没有加入 no-op 测试开关或伪造 expectedFailure。Root 须先在固定候选实际编译与运行，编译／import／setup／零匹配／超时仍不算行为结果。所有既有测试、Queue／合同、共享文件、Package／锁均保持原字节。

本阶段的 startAttempt 只是记录入口，不证明设备已重新核验或用户已新授权，也不解除 Queue blocker；带 operation 的 predecessor 暂不允许替换。已知未发布 part 的严格重新授权路径、durable adapter（包含初始 sequence 映射）、七阶段真实进程、取消撞提交、并发 owner 组合、完整 P1 和 target26 仍为后续必验，不因此删减 #39 验收。

## R6 durable adapter 的危险序列与构建屏障

Root 已在真实 R5 检查点运行 history 12、公开控制 10、去重旧控制 41 共 63 方法，全数通过，failure／error／skip 为零，锁不变。实际仍为 OS27.0.1／Xcode27.3／Swift6.4.4，不是目标26；原两个 sqlite 子进程只证明 SQL 可见性。

本轮先交真实 Store adapter 与最小行为 RED 检查点，不在 Root 回执前同时改 Queue 全阶段流程。adapter 通过明确批准的实际 Queue item snapshot 和既有 ListingSelection 建立稳定 ItemID 映射。批准操作显式安装／保存批次；未批准的 runtime item 不得触发请求。live binding 不 Codable，批准值和历史 mode 均不构成重连或重试授权。

| 危险序列 | 独立预期 |
| --- | --- |
| Store waiting 与 Queue connecting 都用 sequence 1 | waiting 永久保留为持久 1；Queue n 映射持久 n+1，完整保留字段；溢出拒绝。 |
| connecting 插入被真实 SQLite trigger 拒绝 | C2 begin／source verify／begin 均零；原产品失败非零语义不变，不假报 saved。 |
| 真实 SQL 已提交，但 journal ack 挂起时取消 | 先确认取消 actor turn，再放回旧 ack；不产生 verify／begin，不复活该 attempt。 |
| 同一 checkpoint 重送或被修改 | 完全相同的最近值只在真实 SQL 证明仍匹配时幂等返回；改值／旧 attempt／不匹配 SQL 拒绝，不覆盖旧序号。 |
| 合成 managed Queue 真正发布并由 C2 登记 | 保存字节与 C2 正控先成立，再要求历史包含接收／校验／发布／terminal 及真实 C2 登记引用。当前 Queue 只有初始 hook，后者预期暴露行为缺口。 |
| 分成逐字节输入的完整有效合成流 | 保存仍正确；持久 checkpoint 数有固定小上界，历史至少保留完整有效字节，不逐包刷库或仅靠 UI throttle。当前缺少后续观察，预期暴露缺口。 |

本阶段不自动批准 retry、不替换已有 attempt、不消费 operation-bound predecessor 的 localReview。未知结果继续阻塞，已知未发布 part 的严格新授权路径仍是后续必须完成的 AC。Queue／Interfaces 及原 63 测试先保持字节不变；后续阶段观察、bounded sampling、cancel/switch/旧 ack 与 C2 丢返回组合须由此真实 RED 回执再推进。

### R6 候选写入与未运行边界

新增 `TaskJournalDownloadJournal` 实现已编译的 `DownloadLifecycleJournal`，显式 approve 后通过真实 Store 保存批次，再由 Queue 第一个实际 checkpoint 创建与 item／attempt／processEpoch 绑定的 attempt。Store waiting 1 保留，Queue n 完整映射为持久 n+1；确认返回前真实 SQL 已提交。完全相同的最近 checkpoint 重放仍会读取真实 history 核对当前 pointer／序号／字段，不能只信内存已写标志。并发同 item、改值重放、旧 attempt／epoch、跳号和溢出拒绝；不自动创建新的 retry attempt。

新增 `C4DurableQueueTests` 7 方法及独立支持文件。预期 5 个对照通过、2 个行为方法暴露当前 Queue 仍仅发送 initial connecting 的缺口；后两者先要求真实保存字节／C2 登记正控成立，再要求完整阶段／绑定事实及有效字节入库。预计 3 个缺口断言，实际数量必须由 Root 构建回执确定；编译／setup／超时不是这个 RED。事务 trigger、真实提交后 ack 挂起取消、SQL 证明重放、未批准拒绝均有真实 Store 路径。此时不改 Queue，因而不声称阶段频率／新 await owner 全部实现。

新增既有 RetentionProcessHarness 目标下的 `C4TaskJournalReader.swift`：只读打开明确标记的隔离 C4 fixture，以公开 history API 产生有限元数据私有响应；不 prepare、不 reconcile、不触发设备或授权恢复。独立 C4 flag 不匹配时返回 nil，不读取任何路径。使用 descriptor-relative、无链接、普通单链接输入与独占输出，固定诊断不暴露原始路径或异常。main 路由仍未接入、reader 尚未执行；Root 先真实编译本文件，再派唯一 main 作者接线，不能算作已完成跨进程公开 history 验收。

本轮编译、7 方法、旧 63 复跑、reader 和全部 native 项均 **NOT_RUN**。后续还须从真实 RED 进入 Queue 完整观察与受控频率 GREEN、switch／旧 ack／新 attempt、C2 commit 丢返回与取消组合、严格重新授权／未发布 part、七阶段真实进程、完整回归、target26 CI 与双审。原 63 方法、共享文件、Queue／Interfaces、schema、Package 和锁保持冻结。

## Root R6 实际 durable RED 回执

Root 已在真实工程编译 Store、含 C4 reader 的既有 RetentionProcessHarness 及 CLI；7 个 durable 方法中 5 通过、2 个预期行为失败，共 3 个 assertion issues。缺口为真实 managed 保存成功后缺后续阶段／C2 登记引用，以及最终有效字节未入库。实际 C2 保存、SQL-before-source 正控成立。原 63 控制通过，error／skip／timeout 为零，锁不变。平台仍为 OS27.0.1／Xcode27.3／Swift6.4.4；target26 尚未运行，reader 只编译、未接 main。

## R7 全阶段最小 GREEN 候选（未运行）

仅修改 Queue 生产代码；Store 核心、durable adapter、序号映射、Interfaces 和 reader 均冻结。保留 Store waiting 1／Queue n→持久 n+1；连接确认后记录 C2 operation 绑定，再依真实动作记录 receiving、completion/window 等待、validating、publishing、commitUnknown，以及 settled／取消／失败 issue。注册状态来自 C2 原 commit／lookup／ack，未知／review 不被冒充成已登记或无副本。

写入频率独立于 UI：同阶段、同 operation 的有效字节每增加至少 64 KiB 才采样；阶段变化、operation 变化与最终字节强制确认。一个 receive 流串行等待、一次最多一个 durable write，没有逐包任务池。128 MiB 上限对应最多 2048 个字节量子，再加有限阶段／元数据边界；正常生命周期保守上界 2064 行，不是性能实测。本轮 tiny bytewise 正控仍要求不超过原冻结的 16 行。

每个新增写入与 clock await 前后核对 item／attempt／generation／terminal。切换目标仅预留 preflight lease 不等于已取消当前接收者；经验证的 cancel/switch 才改变该 owner。C2 已拥有的发布取消仍按原 join 屏障处理。close 等待在途写入完成；已确认的 sequence 先递增，再判断旧 owner 是否失效，避免取消后重用已提交序号。closing 在取消隔离的单次任务中确认终态，并在确认后重核旧 owner；nil 路径没有新增 await。

日志失败发出 storageFailure 事件并暂停自动后继。物理副本已发布时另保留可查询的历史 storageFailure，继续由原 C2 commit／lookup 决定已保存／已登记事实，不把它们改报无副本。已验证未发布 part 的保全仍由既有 C2／FileStore 处分，未修改 receipt 解析或清理实现。确认等待后以当前 clock 再校验／发布，不用等待前的时间戳放松超时。

新增 `C4DurableLifecycleSafetyTests` 7 方法：真实 validating／publishing／terminal SQLite trigger 故障；terminal 失败保留 C2 登记与字节且不自动发送下一项；publishing 确认挂起时取消 join；真实 commit 成功后丢返回，只 lookup 不重提交；receiving 旧 ack 取消；确认切换目标后旧 ack 不覆盖新 attempt。发布前日志失败另核对原 receipt-bound part、inode、字节及只读 localReview，不能用普通 setup 错误替代保全证明。

上述候选和 7 个安全方法均 **NOT_RUN**，原 7 durable 与旧 63 亦未在本轮复跑；不声称 GREEN。Root 先实际编译，按固定断言运行原 7、旧 63，再跑新 7 安全方法；新行为若出现真实失败先保存 RED，不在回执前修改受测源码。原 70 方法和全部旧 P1／C1／C2／C5 测试逐字保留。

公开 history 独立进程／七阶段进程退出重开、严格新授权及 terminal-owner/localReview 重新尝试、完整回归、target26 CI／双审仍待后续真实验证。此候选不恢复历史 mode/session/keys/流、不自动批准 retry，也没有扩大共享 main／Package／FS／C6/C7 的写集。

## R7 编译回执与 R8 新测试类型适配

Root 在 R7 实际树编译 Store 与既有 helper 成功，但测试目标编译失败：安全测试将 `automaticContinuationPlanned: Bool?` 送入 `AsyncStream<Bool>`，另有登记枚举上下文无法推断。实际执行方法数为零，不是行为 RED，也不是 77 个测试失败；R7 的旧 70／新 7 均没有本轮运行结论。本地 WIP 检查点不等于验收 GREEN。

R8 仅修该安全测试的类型适配：stream 保留原 `Bool?`；消费端先要求事件存在，再要求 optional 字段有值，最后原样断言必须为 false。缺事件／缺字段均失败，不用默认 false 代替见证。登记断言只显式写出实际 `ManagedRegistrationState.registered` 类型，不改变所需状态。其余安全场景、旧测试／fixture、Queue／Store／adapter／reader、Package 与锁保持冻结。

R8 原生编译及测试均为 **NOT_RUN**。Root 必须先 build-tests 成功，再按原 77 方法执行；若编译仍失败，实际方法数仍为零，不将多组 frontend 重复诊断记作行为执行。没有扩大本轮实现范围或放松超时／断言／skip。

## R11 当前 producer 消费与真实进程候选

Root 在实际 68e 检查点核验：C2 receiptObservation 7 个 producer 控制、10 个 localReview/activation 控制通过；原10 retry中 managed-partial 仍在 issue==nil 处真实RED，后续保存尾部未到达。已有C7分类器1方法2issues由独立唯一owner修复，本轮不修改DB/Recovery，也不处理timer #60。

owned消费者现仅接受 `receiptObservation == noReceiptForBoundIntent` 的managed普通残缺分支，保留operation/attempt/current pointer/epoch/sequence、真实terminal custody和same-library-actor-turn首次checkpoint重新查询。未以raw intended或nil retained推断absence，未改原10断言。

新增adapter的nil-default writeObserver，waitingCommitted仅在真实startAttempt事务返回后触发，随后才写connecting。pending Queue checkpoint与实际persistedSequence明确区分；observer不发授权。进程候选重新绑定当前API，waiting已移除测试替代Store调用，改由真实adapter回调hold/kill；所有阶段均通过实际Queue/Store/C2路径。

导入并修改两份正式C4ProcessRecovery候选，旧输入SHA变化不算通过。父进程native等待在一个串行专用队列上执行，child 30秒、child alarm 40秒、kill/reap 5秒，ready/输出上限保留；未reap时毒化预算，禁止继续spawn。仅杀所持Process，未达/超时是setup失败。子进程只执行限定suite的一个请求并退出，不递归全suite。七阶段另含commit-return-lost，共8场景；两次新进程公开history与独立SQL/FS/source log互证，SQLite不是公开history替代。

新增Cold控制仅区分两类事实：真实writer lease在时其他进程拒绝；即使数据库重新打开也不证明旧Queue已经退休。它们不构成冷retry正向验收。当前canonical close会释放writer lock，而journal/pub ack可能仍活跃；不能从epoch不同、history或调用方bool制造冷授权。需要唯一owner提供真实库lease与runtime activity的不可伪造pin/quiescence reservation，以及C2按attempt的正向查询以处理operation尚未写入journal的崩溃窗口。精确请求在私有交接；本轮没有新造FS锁/DDL/receipt解析器或假cold许可。

唯一一次开发build-tests在SwiftPM manifest被sandbox拒绝，测试目标未编译、行为执行0，三份锁前后验证通过；未调整安全配置、权限或重试。当前所有新候选 **NOT_RUN**，未获GREEN。Root应在冻结点集成G1/Opus2共享artifact、重核绑定后实际构建和执行；冷重试入口与跨进程新授权/新attempt0字节仍BLOCKED，未完成#39或Ready/Draft门禁。

## R16 已编译 A/B 的实际 cold 消费候选

Root 在 5a42 检查点已实际完成 strict helper/test build、A custody12+B attempt7及105原控制，完整 Kit229/Store263/CLI15共507通过，fail/error/skip零；这是本轮输入，不是新实现验收。平台OS27.0.1/Swift6.4.4，不替代target26。历史R11的canonical API缺口已经R15补齐，本轮不重放旧候选。

新增公开 `authorizeColdRetry(approval:replacing:)`：fresh Queue/ListingSelection批准后仅保存真实quiescence reservation；无C4 attempt写、无source动作。first connecting通过同library actor的promotion body新查 `downloadAttemptReview`，核库/batch/source/attempt/op/current pointer/epoch/sequence，原validatedWrite原子新增ordinal+1、waiting1/connecting2和零字节。C2 runtime ItemID只按canonical intent的attempt归属映射，不当C4稳定ItemID使用。unknown/registered/savedPending/不一致均拒绝；nil operation仍查B，两表正向noBound才可作absence事实。没有raw receipt SQL、reconcile或从文件名猜登记。

所有实际adapter在warm prepare/createBatch之前持activity/lifetime call，journal写另持实际call；cold first body失败也先保留返回activity/unresolvedCall再result.get。catch/deinit不退休，不盲mint或重试写。显式durable resolution只读实际已提交行或完整原行/无新attempt的事务结果，完成对应真实call。history也按attempt补canonical强事实，不制造C2 recovered=false或新授权。

Queue新增不可外部构造的有限退休证明：C4 opt-in shutdown/明确retire/成功terminal handoff先永久封住enqueue/start/control/advance/reconcile，再通知实际adapter。idle、record、finished均不退休，nil/P1原路径不增加此语义；未返回journal、C2 publisher、source.end或mandatory cleanup期间不能seal。wrapper必须forward，漏通知仍busy。未用cold reservation可显式cancel；同owner/successor竞争由canonical实际资源控制，而不是bool/epoch。

新增11个runtime集成方法和4个self-child cold方法（参数各3/3，共8个process parent case）：真实producer hold/kill/reap后，新进程open实际lease、fresh Session/List/P1 verifier和cold入口，完成0起步/ordinal+1/完整合成字节/C2登记，保留旧part、旧history和其他item。另验无授权启动只读、未知/已登记/已发布拒绝、live核验失败零download begin、取消/竞争/旧proof、丢first-write返回后实际echo。新子进程仅指定suite/请求，私有marker、PID/owner/nofollow/长度上限、30秒/40秒/5秒reap与失败预算不变；不新建helper/DDL/CI。

当前全部新代码与测试 **NOT_RUN**，本轮遵守delegator executor未native构建/运行。旧507源码/断言未改。透明record-only wrapper通过真实调用的TaskLocal route登记实际adapter，永久seal后转发同一真实证明；route仅通知关系，不判断quiescence、不持canonical token，最多8个实际接收者。显式retirement接口存在时不走兜底，漏forward仍busy；丢调用上下文且没有显式forward同样busy。没有反射/扫描wrapper或catch释放pin。新增透明转发正控，旧fixture无需改动。全新实现仍NOT_RUN，不宣称507兼容PASS、整票Ready或CI通过；Root须实际编译/新19case/原507/目标26验证。

## R17 cold 编译屏障修正（未运行）

Root 对 R16 做了真实 strict Swift6 build-tests，exit1、行为执行0，首处诊断为 TaskJournalDatabase 的 guard 最后条件使用 Optional.map 尾闭包被解析成 guard body。它不是行为RED。R17仅将该 map 的闭包括号化，nil/some operation比较、epoch/pointer/sequence检查与同事务拒绝语义完全保留；不调整cold/warm契约或任何断言/超时。其余owned差异已做静态审阅，静态审阅不代替Swift编译，也不声称排除了后续诊断。

计数纠正：原507独立方法 + 新15方法（runtime11/process4）= 全量预期522；KitStore预计507、CLI15。process参数分支8次独列，新增父调用总19，不加成19个独立方法；R16私有报告的526为历史计数错误，不继续使用。不删任何positive3stage/refusal3stage/noGrant/liveRefusal场景。

本轮未执行native。Root先重新strict build-tests，成功后再当前CLI/Retention、runtime11/process4（8参数调用）/原warm10/canonical21，随后完整回归。编译失败时方法数仍0，不能以重复frontend诊断统计测试失败；当前行为及Ready均未验证。
