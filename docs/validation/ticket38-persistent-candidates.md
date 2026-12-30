# #38 · 持久候选与标题保留

## 当前集成验证（Root）

**检查点 `18cebb27997474b09f5765d6005f0af507bf3835` 已吸收 master `2d433ab`；Root 在该实际源码独立跑通 Store 203、Kit 220、CLI 15，共 438 个方法，零失败、错误或跳过。** 下文保留此前各阶段的原始状态，不代表当前待验范围。

- 原 11 项旅程、8 项候选测试、8 项新增严格重验与负控、72 项 Listing/P1/C2 控制，以及 38 项已合入 C7 测试均通过；这些是全量的子集，不重复计数。
- 真实 PR46Host 从本树固定源码构建并绑定输入和可执行文件；只使用提交完全匹配的本地 Git 子模块缓存，未改 Package、依赖锁、全局配置或 TLS。GRDB 仍为 7.12.1。
- 实际平台：macOS 27.0.1 / Xcode 27.3 / Swift 6.4.4，不代替目标 26 CI。
- 当前候选的目标 26 CI、独立双审及最终 Root 门禁仍待完成；本票不因本机通过自动关闭。
- 此后若仅刷新本文，运行源码和冻结断言须与该检查点逐文件一致，并明确复用上述同源执行证据；不得冒称重新执行了未运行的测试。

## 历史阶段记录

以下是各阶段当时的实施与验证记录；阶段中的 NOT_RUN 只描述当时状态。

## 当前 R9：选中目标严格重验与有效候选投影待 Root 验证

当前检查点 `9347bc9c1a5a30054937335461c458746d11a396`。Root 已真实编译R8并执行新增11方法：5失败方法、6断言issue（缺失/损坏各一参数case），6方法通过，其中标题3项通过；原8+72控制全通过，error/skip均0。失败均为持久库存统一 needsRevalidation 导致的选择/多版本行为差异；对应C2下载、替代、投影及独立重开尚未到达，不能写已验收。

本轮实现 `LibraryCandidateRevalidating` 与真实库存接线：只查已验证来源/所选目标的现有metadata索引，复用C1/C2同一严格文件校验（真实受管FD、长度、共享Ogg、摘要及对象/路径复核），完成后再次核对选中见证。返回当前verified/missing/damaged或needsRevalidation，不用stat缓存冒充有效。不确定、临时I/O/链接/过程中对象漂移仍明确阻断；全坏仍返回缺失/损坏候选，不能变none。raw candidateSnapshot继续是保守归属观察，不持久保存健康或授权。

有效投影只消费C2既有checked receipt/registered结果：本次严格有效的副本与已提交replaceConfirmedUnusable链正向绑定后，才让同录音ID/同内容的已证坏历史退出候选；审计行和旧文件不删。多有效不同内容、不同逻辑ID、没有替代凭据、以及未知健康不做任挑合并。C2仍唯一负责保存/取消/发布/登记及完整part保全；本轮增加的接点只读，不执行reconcile或改变状态。

C2存在未结案receipt/待登记/待核对结果时，即便尚无录音或副本行，也通过独立 `hasUnsettledDownload` 事实明确阻断，不虚构ID或将完整未发布part叫missing。归属库存本身仍使用现有source索引；未结案交接仅扫描未结案状态的小型intent/receipt metadata，逐项协作取消，不读取其文件内容或扫描摘要。不为此引入JSON/schema/索引迁移或占用C4序号。

严格读取的取消合作仅由C3显式启用，在文件chunk循环和共享Ogg调用前后检查；C1/C2原提交路径保持默认关闭，取消裁决不变。Ogg内部同步校验本身没有新增逐页取消承诺。

新增8方法（1方法2参数，共9调用）的独立控制：真pending/临时不可验证、已证缺失损坏不变none、同名对象漂移、严格重验途中取消、1000个不相关持久副本只读metadata且仅选中目标做内容校验、receipt完整未发布part阻断空目标、不以ID/hash推断替代、真实连续C2替代链保留全部审计。另获批的唯一阶段方法保留名称/fixture及raw pending断言，将临时阻断断言迁移为真实重验/非空verified见证；其他原C3方法、新11方法及全部旧断言/fixture均冻结，精确例外diff已交Root。

本轮一次授权build-tests自检在manifest阶段被sandbox拒绝，未到源码编译；锁前后检查通过。未绕过或重试。**本轮源码编译、11项GREEN、所有新增控制、下载替换和独立重开均NOT_RUN**。下方记录仅代表原阶段。Root在同一实际源码上构建并核实际到达的断言/参数case，未到达不能算通过；目标26/CI/双审/H1/#17及合入/关票保持独立。

## R7 历史阶段记录

### R7：标题最小实现与真实库存闭环 RED 请求

基线为 `6573c31520607600f89663183c50bfa334a7efdc`。Root 已在该阶段实际验证原 C3 8 方法及 Listing/P1/C2 72 控制，0 failure/error/skip；平台为 OS27.0.1 / Xcode27.3 / Swift6.4.4，不是目标26。下方 R1/R2 的 NOT_RUN 是当时记录，不覆盖这一已发生的最小 GREEN。

本轮新增字段级 `KoeLibrary.setTitle`，实现已编译声明 `LibraryTitleUpdating`：通过现有 actor / writer lease / validatedWrite，只更新既有 title 列，不覆盖 operation request、来源、副本或关联记录；nil 只清空标题。不增加迁移、schema、依赖、健康缓存或其他保存/取消权威。当前实现尚未由 Root 编译/执行，不能宣称标题行为通过。

新增 C3OwnedCoreTests 的 11 方法（其中1方法2参数，共12次方法调用）准备如下真实链路：标题更新及清空→子进程重开；C2 receipt持久后确定窗口改名→提交；public持久库存→P1正常/强制选择→C2合成下载→关闭→既有KoeCLI子进程查询。覆盖同源同内容保ID/标题、缺失/损坏替代及审计保留、异来源/异内容不合并、多有效版本明确歧义、未知链接替换明确阻断、完整未发布part保留待核对。只有标题交错的独立控制使用显式 supplied inventory，其余闭环使用真实 LibraryCandidateInventory。

本轮刻意保留库存当前“有记录就明确阻断”的实现，先交可编译行为 RED 请求；健康目标本应在严格重验后成为可选 verified，当前会被 inventoryFailure 阻断。尚未运行，不能把静态预期记为真实 RED，也不能把被阻断后的 C2 / 子进程断言计为通过。初次编译失败、缺 helper、零发现或超时都不是有效行为 RED。

原8方法及全部旧断言/fixture不变；本轮未使用用户允许的单个阶段断言迁移例外。Root 实际跑出行为 RED 后，再在后续冻结轮次落实目标严格重验/有效投影，并按批准边界把该阶段断言迁移为真实重验见证、保留真 pending/坏件不变 none 的独立负控。不会用弱 stat 缓存宣称有效，不对千条全量摘要，不占用 C4 sequence4，不因等待未来迁移阻塞普通重验/标题。

本轮 native / 新测试 / 后置路径 / 目标26 / 双审均 NOT_RUN；构建执行人为 delegator，整票未完成。离线合成验证不替代 H1 / #17；最终 PR 直接 master，合入与关票另行决定。

## R1 / R2 历史记录（以下状态仅对应原阶段）

阶段：C3 最小 GREEN 接线待 Root 实跑；整票未完成。工作名 Spec11，父票 #35。本轮源码基线 `fe5feed207c267bb20caa68b38e10eb4a45f8e9e`，由实际 RED 检查点 `2506026cf1bf5cdfb6aca3aea64e2fc2cf4f4493` 重放到 Root 已读回的默认分支提交 `dd5b099313718e24570665585e107ae7fd746b69`。原登记/RED 回执保留，不覆盖历史。规格中的早期“未授权”段落不作为本次明确派工的阻塞。

Root 已在实际工程编译契约并构建既有 KoeCLI helper：OS27.0.1 / Xcode27.3 / Swift6.4.4；8 方法中 2 失败方法、6 断言 issue，6 个正确对照通过，errors=0、skips=0，测试退出 1。独立进程读取对照通过。失败是 P1 未调用目标库存入口的有效行为 RED，不是编译、缺 helper 或超时。

本轮仅改选择入口的协议分派，仍使用隔离合成材料；构建/执行人为 delegator。新接线的编译、8 方法 GREEN 和既有控制均 **NOT_RUN**，不能把 Root 的上一轮 RED/对照回执当作本轮 GREEN 或目标26验证。

## 先冻结的危险序列与独立预期

| 序列 | 独立预期 | 本阶段归属 |
| --- | --- | --- |
| 新库无候选 → 完整合成清单 → 真实持久 inventory → prepareSelection | 可以选择新录音，候选为 none、downloadRequired 为 true；不能因调用了错误的全量入口阻塞 | Root 已实跑的行为 RED |
| 库中有不相关 pending 记录 → 选另一目标 | 目标索引查询仍为空且可以选择；不相关待重验不能把整库变成阻塞或诱导遗漏 | Root 已实跑的行为 RED |
| 已登记完整副本 → 查询同目标，尚未做 C3 重验 | 保留稳定 ID/标题/摘要，明确阻断，不把 pendingReview/needsRevalidation 映射成 verified、damaged 或 none | 正确安全对照 |
| 相同内容来自另一 verified source | 原记录留在原来源，另一来源查询为空；metadata 不分配永久 ID | 正确来源隔离对照 |
| 库关闭 → 预建既有查询 helper 的独立进程打开 | 仍读到相同 ID/标题/摘要及文件字节，零卡请求；不能把当前进程对象缓存当持久化 | 独立进程正控 |
| 标题更新与 C2 登记在确定窗口交错 | 只改 title 字段，不重写 immutable operation 请求；后提交不能丢用户标题 | 下一行为轮，NOT_RUN |
| 改标题 → 外部移走旧件 → 同源唯一目标同内容重下 → 新进程重开 | 原 RecordingID 与用户标题、新 CopyID；旧历史保留，逻辑录音只一条 | 完整闭环下一轮，NOT_RUN |
| 属性/同名对象变化 → 选择目标 | 待重验，不等于已损坏；目标严格重验或明确停止，不省略成 none | 缓存/重验下一轮，NOT_RUN |
| 已替代坏历史 / 全坏 / 多内容有效版本 | 只将有正向替代关系的坏历史退出投影，保留审计；全坏不伪造可用，多有效仍歧义 | 投影下一轮，NOT_RUN |
| 千条索引库存 → 目标查询/取消 | 不在 copies 预算中全量重算摘要；取消能退出；仅选定目标严格校验 | 资源/取消下一轮，NOT_RUN |

## Phase1 API 与实现边界

- `TargetedCandidateInventory` 是现有 `CandidateInventory` 的附加协议；仍保留旧 `copies()` 兼容入口。新方法接收实际选择的 `RecordingEntry` 与当前 `IdentityEvidence`。R1 未接线产生真实 RED；R2 在原 deadline 内对支持该协议的库存传入重新核验后的 current 与当前已验证来源，旧库存仍走 copies()。前后会话/操作时序核验与原错误映射不变。
- `LibraryCandidateTarget` 是验证来源及规范化 metadata 的查询值，**没有 ID 构造/永久唯一约束**。复用已有 P1 解析与时间规范化；查询兼容已有两种时间表示，使用现有候选索引。
- `LibraryCandidateInventory` 使用真实 KoeLibrary/SQLite 目标查询；无目标的全量调用明确 targetRequired。空目标可返回空数组，已有但未重验的记录明确 needsRevalidation。这个阶段不创建“已验证”缓存，也不假称完整投影已经实现。
- `candidateSnapshot(for:)` 只读候选及健康事实，不授予下载/发布/删除权限。`CopyHealth` 增加已证 damaged，与 needsRevalidation/pendingReview 分开；本阶段原始历史查询继续保守返回 pendingReview。
- `LibraryCandidateRevalidating` 与 `LibraryTitleUpdating` 的声明已由 Root 在上一轮实际编译，**KoeLibrary 还没有这两个协议的实际 conformance**。不得声称它们已被 C4 或产品消费，也不以缺 conformance 造编译错误 RED。

## 数据与共享边界

phase1 不新增 DDL、不占业务序号；现有 C1/C2/C5 catalog 原样。标题字段已经存在，无需制造标题迁移。后续本票确需持久验证观察时，提交 C3 独立 DDL/校验描述，经唯一 owner 按真实合入顺序登记；不预建 C4 表，不把声明登记当执行迁移。仅私有共享请求记录候选 schema 的待评审边界。

LibraryDatabase、Package、既有进程 helper 的本轮唯一 writer 为 C3；C4 独占的 DownloadQueue/Interfaces 不改。Package/依赖锁与现有 helper 本阶段不改，复用既有 KoeCLI 查询子进程。C2 保存/取消/提交未知及唯一完整 part 保全权威原样，既有测试与断言冻结。

## 验证状态

- 已运行（归属 Root）：phase1 实际契约编译、KoeCLI 构建、8 方法 SQLite/选择入口测试及独立查询子进程；2 个真实失败方法、6 个正确对照，失败断言共 6 个。错误和跳过均为 0。
- 本轮未运行：最小目标入口分派的编译与相同 8 方法 GREEN、既有 Listing/P1/C2 控制。原测试、断言和样本逐字冻结；本轮没有添加测试或改期望。
- 仍未实现/未验：标题更新、严格重验/健康缓存、迁移、完整强制重下闭环；没有提前接入 C4。
- 目标26 CI、双审、真卡 H1/#17 和合并授权独立；不以 OS27 或合成结果替代。

Root 在同一冻结源码上按原 selector 运行后再续轮。没有替代运行器、私有源码镜像或登记覆盖。
