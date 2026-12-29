# P2a（Spec35）规格、工单与阶段 checkpoint

当前 accepted source 为 `d9988f9734b125b2352b96b05f27a310d13fb85d`。Spec11 是
本组规格的工作名，GitHub 父票是 [#35](https://github.com/anzchy/koe/issues/35)，
不是既有 P1 Issue #11。Spec10/P1 #10 与 #11–#17 均已关闭，master 已接受 P1。

本次准备的是已交付 C1/C2/C5 与 CI49 的阶段 PR，不是 Spec35 全部完成声明。
当前状态、公开证据、平台/跳过项与未完成边界统一见
[阶段 checkpoint：C1/C2/C5](../../validation/spec35-checkpoint-c1-c2-c5.md)。

| 范围 | 当前状态 | 本阶段边界 |
| --- | --- | --- |
| C1 #36 | 已关闭，已合入 Spec35 | 最小持久库；原 PR44 |
| C2 #37 | 已关闭，已合入 Spec35 | 文件发布/登记与恢复；PR46 主实现 + PR52 AC15/16 补证 |
| C5 #40 | 已关闭，已合入 Spec35 | 留存事实；PR45 |
| CI49 | 已合入，随阶段进入 | owner、计时与有界失败诊断 |
| C3 #38、C4 #39、C6 #41、C7 #42、C8 #43 | 仍 open | 不宣称实现或验收完成 |
| 父票 #35 | 保持 open | H1 真卡闭环与其余父票门禁未完成 |

- [规格](spec.md)：范围、验收与非目标不变。
- [已确认决定](decisions.md)
- [八票、直接依赖与当前状态](tickets.md)
- [原咨询综合与分歧](consultation-r2-synthesis.md)：历史待定状态已由 decisions.md 取代。

`c866436f43c4df04aad5a18f3f5cec154018d949` 保留为当时设计使用的 P1 参照，
不是当前 accepted Spec35 源码。当前阶段源为上述 d998；目标 master 固定为
`9e1bf79d789aa105826cacef61e2382cd3656721`。阶段文档更新后的新 head 对 master
全差异双审与 CI，仍由 Root 在阶段 PR 上核验，不预写 PASS。

#17 的基础验收已关闭；这不代表未来所有硬件场景通过。新的真实设备/中断场景
仍须对应范围授权，C8 与父票 H1 不因 #17 关闭自动完成。正式三栏 UI、播放器、
转录、Wi-Fi PR53、策略 PR51 均不在本 checkpoint 的交付声明内。
