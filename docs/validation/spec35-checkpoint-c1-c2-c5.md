# Spec35 阶段 checkpoint：C1 / C2 / C5 与 CI49

本页整理已交付部分回 master 的阶段 PR 准备状态，不扩产品范围，不宣称 Spec35
全部完成、父票关票或阶段 PR 已验收。工单状态与测试/CI/审查结果来自 Root 已核实
的本轮输入；本文仅离线核对当前树及已知 Git 对象，没有联网、重跑测试或读取受保护
私有回执。公开链接仅作证据索引，不展示私人路径或原始日志。

## 固定对象与命名

| 对象 | 固定值 / 含义 |
| --- | --- |
| 当前 accepted Spec35 source | [`d9988f9734b125b2352b96b05f27a310d13fb85d`](https://github.com/anzchy/koe/commit/d9988f9734b125b2352b96b05f27a310d13fb85d) |
| 阶段 PR 目标 master | [`9e1bf79d789aa105826cacef61e2382cd3656721`](https://github.com/anzchy/koe/commit/9e1bf79d789aa105826cacef61e2382cd3656721) |
| 本轮文档分支 | `release/spec35-checkpoint-r1`；新文档提交/PR 由 Root 后续处理 |
| P1 | Spec10 父票 #10 与 #11–#17 均关闭，master 已接受 P1 |
| P2a / Spec11 | Spec11 是工作名，父票为 [#35](https://github.com/anzchy/koe/issues/35)，不是已关闭的 P1 #11 |
| 历史设计参照 | `c866436f43c4df04aad5a18f3f5cec154018d949`，仅是当时 P1 参照，不代替 d998 |

当前 d998 的 Git 对象确为 PR52 合并提交；相对固定 master 的差异包含 Store、C2
下载交接、C5 留存与 CI49 交付。该对象核对不等同于本页重新执行验收。d998 上已有
组合证据也不能预先给文档更新后的新 head 或本 checkpoint 对 master 全差异签字。

## 范围与八票状态

本阶段包含 C1 最小持久库、C2 文件发布/登记与恢复、C5 留存事实，以及 CI49 的
owner/计时/有界失败诊断。Wi-Fi [PR53](https://github.com/anzchy/koe/pull/53) 与
策略 [PR51](https://github.com/anzchy/koe/pull/51) 不在本 checkpoint。

| 工作编号 / 工单 | 状态 | 原直接内部前置 |
| --- | --- | --- |
| C1 [#36](https://github.com/anzchy/koe/issues/36) | closed，已合入 Spec35 | 无 |
| C2 [#37](https://github.com/anzchy/koe/issues/37) | closed，已合入 Spec35 | C1 #36，已关闭 |
| C3 [#38](https://github.com/anzchy/koe/issues/38) | open，未完成 | C2 #37，已关闭 |
| C4 [#39](https://github.com/anzchy/koe/issues/39) | open，未完成 | C2 #37，已关闭 |
| C5 [#40](https://github.com/anzchy/koe/issues/40) | closed，已合入 Spec35 | C1 #36，已关闭 |
| C6 [#41](https://github.com/anzchy/koe/issues/41) | open，未完成 | C2 #37，已关闭 |
| C7 [#42](https://github.com/anzchy/koe/issues/42) | open，未完成 | C2 #37 与 C5 #40，均已关闭 |
| C8 [#43](https://github.com/anzchy/koe/issues/43) | open，未完成 | C3 #38、C4 #39、C6 #41、C7 #42，仍 open |

父票 #35 保持 open。只更新状态，不增加依赖、验收或非目标；各票契约与直接关系
仍见[八票索引](../plans/spec-11-p2a/tickets.md)及其原票面。

## 交付与公开证据索引

| 交付 | 固定来源与证据 | 可以说明 / 不可外推 |
| --- | --- | --- |
| C1 #36 | [原 PR44](https://github.com/anzchy/koe/pull/44)；[工单 #36](https://github.com/anzchy/koe/issues/36)；[GRDB 资格记录](c1-grdb-qualification.md) | C1 已关闭并进入 Spec35；资格探针只是其固定范围，不等于 C7 或全部产品验收 |
| C2 #37 | [PR46 主实现](https://github.com/anzchy/koe/pull/46) + [PR52 精确 AC15/16 补证](https://github.com/anzchy/koe/pull/52)；[#37 关闭记录](https://github.com/anzchy/koe/issues/37#issuecomment-8176060205)；[AC15/16 记录](c2-acceptance15-16.md) | 发布/登记/恢复与精确补证进入阶段；不外推 C3/C4/C6 或 H1 完成 |
| C5 #40 | [PR45](https://github.com/anzchy/koe/pull/45)；[#40 关闭记录](https://github.com/anzchy/koe/issues/40#issuecomment-8180214068)；[C5/C2 分阶段整合记录](c5-c2-integration.md) | 留存事实进入阶段；历史未验条目只在原阶段成立，不抹掉旧记录 |
| CI49 | [PR49](https://github.com/anzchy/koe/pull/49)；[组合记录](ci49-c5-baseline-integration.md)；[owner 与计时设计/记录](ci-speedup-plan.md)；[有界 shared 失败摘要记录](ci-shared-failure-summary.md) | owner、计时、有界失败诊断已合入；不将后续通过说成历史失败根因已修复 |

这些仓库内记录含各自历史固定对象与执行边界，不回写其原始回执或旧数值；本页当前
组合汇总以 accepted d998 为索引；本机实际执行源及复用关系见下节。C5 PR45 R4 的独立 Opus/Agy PASS 与原 CI 12 jobs，以及 PR52
组合 R1 的独立双审 PASS，只属于各自固定对象，不是本 checkpoint 对 master 全差异
的双审。原审具体 base/head 与报告由 Root 在阶段审查包中对应原 PR/回执核对，本页
不凭这些摘要补写新的审查签字。

## 实际源 00b 的组合本机验证及树等价复用（Root 已核实输入）

完整本机 auto 的实际执行 HEAD 是
[`00b21308099c891c0150d6e57537acd1aa9a1cd1`](https://github.com/anzchy/koe/commit/00b21308099c891c0150d6e57537acd1aa9a1cd1)，
之后正常合入产生 accepted d998。两者整棵 tree 均为
`3ebadb56522643da9285d3fea53574f4c0ee832e`；apps、tools、.agents、contracts、.github
输入树也逐字相同，已以固定 Git 对象核对。本页对 accepted d998 复用的是这个
相同代码树的原实测，**不是在 d998 重新执行了本机全量**，也不是从不同输入的
相邻提交推算通过。文档提交后产生的新 head 仍由 Root 核定适用证据与 CI/审查。

实际环境为 **macOS 27.0.1 / Xcode 27.3 / SDK 27.3**，不写成目标 26 环境。

| 范围 | 结果 |
| --- | --- |
| Kit | 358 方法：KoeKitTests 220 / KoeStoreTests 138 |
| CLI | 15 方法 |
| Probe | 180 方法 |
| Python | 403，0 failure/error/skip |
| skills | 257，0 failure/error/skip |
| 合成回放 | 9 |
| 构建与门禁 | PR46Host / RetentionProcessHarness 双 helper、App build、iOS 共享 compile、安全与锁检查通过 |

上述本机组合汇总均为 0 failure/error/skip。helper 构建不混进测试方法数；App build
不表示已启动、交互或用户流程通过，iOS 共享 compile 也不表示实际 iOS 测试/真机完成。
本页未重跑这些命令；复用仅基于上述整树及输入树一致，实际执行源仍明确记为 00b。

## 精确 d998 合并后 CI（Root 已核实输入）

- [P1 run 52460239958](https://github.com/anzchy/koe/actions/runs/52460239958)
- [delegator run 52460240040](https://github.com/anzchy/koe/actions/runs/52460240040)

“精确 d998”的新鲜执行仅指这两次合并后 CI，不指上一节本机 auto 重跑。两次 run
合计 **10 jobs、两个 final 成功**。实际环境为
**macOS 26.7.3 / Xcode 26.6 / Swift 6.3.3 / SDK 26.5**。

| 范围 | CI 结果与覆盖边界 |
| --- | --- |
| Kit / CLI / Probe | 358 / 15 / 180 方法 |
| Mac native Python / skills | 11 / 257 |
| Linux Python | 403 发现 / 384 执行 / 19 平台跳过 |

原 18 个平台跳过由相应 Mac owner 覆盖。额外一个默认 native 因果对照不由 CI-only
选择，只在本机 27 全量 Python 403 中实测；不把 CI 写成完整 403 零 skip，也不以
最终 job 成功抹掉平台跳过或这个选择边界。

## C2 补证与真实幂等键负控

AC15/16 新补证是 **2 方法 / 4 参数化场景**；旧缺失/损坏替代为 **1 方法 / 6 参数化
场景**。方法与参数场景分开统计，不写成新增四个方法。

Root 已在独立临时树真实移除 handoff operationID 主键及相应查重短路，冻结旧测试，
完成 **原版 PASS 1 → 负控 FAIL 1 且 2 个行为 issue → 恢复 PASS 1**。它说明该旧方法
能实际检出精确幂等键被去除；不是编译错误、超时、迁移打不开、零发现，也不是历史
删除 unknown-result lookup 的另一种负控。本页只索引 Root 已核实事实，没有在此
重新运行错误变体、修改产品或测试。

## 尚未完成与阶段 PR 门禁

- C3/C4/C6/C7/C8、父票 #35 和 H1 真卡闭环保持未完成，不将 C1/C2/C5 关闭外推到它们。
- 正式三栏 UI、播放器、转录不在本阶段完成声明；Wi-Fi PR53 与策略 PR51 继续独立。
- #17 已完成并关闭其基础验收，不是未来全部硬件场景的通行证。新设备、真实中断等
  场景仍要对应范围授权；真实重启、换卷、断电及 C8/H1 不在本阶段完成声明内。
- 历史 C5 CI [52231182393](https://github.com/anzchy/koe/actions/runs/52231182393) 与
  [52301766422](https://github.com/anzchy/koe/actions/runs/52301766422) 根因仍 **UNKNOWN**；
  后续绿色不等于根因修复或 flaky 已确证。
- 文档提交后的新 head、阶段 PR 对固定 master 全差异的双审与 CI 仍由 Root 核验。
  当前页面不预写 PASS、Ready、已发布或已合入 master；合入/发布仍按用户对应授权。

[返回规格与状态入口](../plans/spec-11-p2a/README.md)。本页是已交付部分的阶段发布
准备与证据索引，不修改八票契约、验收、直接依赖或非目标。
