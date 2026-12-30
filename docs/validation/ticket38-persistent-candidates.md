# #38 · 持久候选与标题保留

阶段：C3 phase 1，契约与行为 RED 待构建。实施基线 `4b6c877c9a7d96f7fbcd7233e31eac2a18d55845`；工作名 Spec11，父票 #35。用户本轮已明确授权开工；规格中的早期“尚未发布/未授权”段落保留为历史，不是本阶段的阻塞。

本阶段只使用隔离合成文件与真实库入口。构建/执行由 delegator 完成；当前没有编译、测试、进程或平台 PASS/RED 结果，不把预期当实际证据。缺 helper、编译失败、零发现、超时均为 setup/能力问题，不算行为 RED。

## 先冻结的危险序列与独立预期

| 序列 | 独立预期 | 本阶段归属 |
| --- | --- | --- |
| 新库无候选 → 完整合成清单 → 真实持久 inventory → prepareSelection | 可以选择新录音，候选为 none、downloadRequired 为 true；不能因调用了错误的全量入口阻塞 | phase1 行为 RED 请求 |
| 库中有不相关 pending 记录 → 选另一目标 | 目标索引查询仍为空且可以选择；不相关待重验不能把整库变成阻塞或诱导遗漏 | phase1 行为 RED 请求 |
| 已登记完整副本 → 查询同目标，尚未做 C3 重验 | 保留稳定 ID/标题/摘要，明确阻断，不把 pendingReview/needsRevalidation 映射成 verified、damaged 或 none | 正确安全对照 |
| 相同内容来自另一 verified source | 原记录留在原来源，另一来源查询为空；metadata 不分配永久 ID | 正确来源隔离对照 |
| 库关闭 → 预建既有查询 helper 的独立进程打开 | 仍读到相同 ID/标题/摘要及文件字节，零卡请求；不能把当前进程对象缓存当持久化 | 独立进程正控 |
| 标题更新与 C2 登记在确定窗口交错 | 只改 title 字段，不重写 immutable operation 请求；后提交不能丢用户标题 | 下一行为轮，NOT_RUN |
| 改标题 → 外部移走旧件 → 同源唯一目标同内容重下 → 新进程重开 | 原 RecordingID 与用户标题、新 CopyID；旧历史保留，逻辑录音只一条 | 完整闭环下一轮，NOT_RUN |
| 属性/同名对象变化 → 选择目标 | 待重验，不等于已损坏；目标严格重验或明确停止，不省略成 none | 缓存/重验下一轮，NOT_RUN |
| 已替代坏历史 / 全坏 / 多内容有效版本 | 只将有正向替代关系的坏历史退出投影，保留审计；全坏不伪造可用，多有效仍歧义 | 投影下一轮，NOT_RUN |
| 千条索引库存 → 目标查询/取消 | 不在 copies 预算中全量重算摘要；取消能退出；仅选定目标严格校验 | 资源/取消下一轮，NOT_RUN |

## Phase1 API 与实现边界

- `TargetedCandidateInventory` 是现有 `CandidateInventory` 的附加协议；仍保留旧 `copies()` 兼容入口。新方法接收实际选择的 `RecordingEntry` 与当前 `IdentityEvidence`。RecordingListing 的接线留在 RED 实跑之后，不先改到 GREEN。
- `LibraryCandidateTarget` 是验证来源及规范化 metadata 的查询值，**没有 ID 构造/永久唯一约束**。复用已有 P1 解析与时间规范化；查询兼容已有两种时间表示，使用现有候选索引。
- `LibraryCandidateInventory` 使用真实 KoeLibrary/SQLite 目标查询；无目标的全量调用明确 targetRequired。空目标可返回空数组，已有但未重验的记录明确 needsRevalidation。这个阶段不创建“已验证”缓存，也不假称完整投影已经实现。
- `candidateSnapshot(for:)` 只读候选及健康事实，不授予下载/发布/删除权限。`CopyHealth` 增加已证 damaged，与 needsRevalidation/pendingReview 分开；本阶段原始历史查询继续保守返回 pendingReview。
- `LibraryCandidateRevalidating` 与 `LibraryTitleUpdating` 为待编译签名合同，**KoeLibrary 还没有这两个协议的实际 conformance**。不得声称它们已被 C4 或产品消费，也不以缺 conformance 造编译错误 RED。

## 数据与共享边界

phase1 不新增 DDL、不占业务序号；现有 C1/C2/C5 catalog 原样。标题字段已经存在，无需制造标题迁移。后续本票确需持久验证观察时，提交 C3 独立 DDL/校验描述，经唯一 owner 按真实合入顺序登记；不预建 C4 表，不把声明登记当执行迁移。仅私有共享请求记录候选 schema 的待评审边界。

LibraryDatabase、Package、既有进程 helper 的本轮唯一 writer 为 C3；C4 独占的 DownloadQueue/Interfaces 不改。Package/依赖锁与现有 helper 本阶段不改，复用既有 KoeCLI 查询子进程。C2 保存/取消/提交未知及唯一完整 part 保全权威原样，既有测试与断言冻结。

## 验证状态

所有新 Swift 文件、原生构建、SQLite 测试、子进程、目标平台编译及行为 RED/GREEN 均 **NOT_RUN**。Root 需在冻结源码上构建实际工程、确认方法发现与后置路径，回传日志/回执后才进入下一轮实现。没有创建替代运行器、私有源码镜像或默认分支合入授权。H1/#17 真卡场景仍独立待授权，离线结果不替代它们。
