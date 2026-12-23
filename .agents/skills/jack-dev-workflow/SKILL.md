---
name: jack-dev-workflow
description: "Jack 的向导式研发工作流：把 Matt Pocock 的 skills（grill-with-docs / prototype / to-spec / to-tickets / implement）与 Rattle On 的三个插入点（Predesign / Design Tests / Audit·Verify）串成一条从需求到合并的流水线，并按风险 A/B/C 选择验证强度。用于 /jack-dev-workflow，或当用户说‘走完整开发流程 / 重设计一个功能 / 从需求到交付怎么推进 / 把 grill 到 merge 串起来’时。它只做向导（逐步指出该调哪个 skill、在哪插 Rattle、过哪个闸口），不自动替用户链式触发子 skill。"
---

# jack-dev-workflow（向导式）

把一次功能开发按固定顺序走完，每一步告诉用户**此刻该调哪个 skill、Rattle On 在哪插、过哪个闸口才能进下一步**。本 skill 是**向导/playbook**：你负责引导、判断风险、给出该步的 prompt 与退出条件；实际的子 skill 由用户或你在用户确认后手动触发，**不在本 skill 里自动链式调用**。

来源与完整细节见仓库文档 `docs/research/Mado_Rattle-On_Workflow_Best_Practices.md`（流程图在 §2，每步 prompt 在 §3，风险分级在 §4，证据归属在 §6）。本文件是它的可执行浓缩版。

## 调用时先做两件事

1. **读项目既有规则**：先读目标仓库的 `AGENTS.md`/`CLAUDE.md`、设计系统、功能账簿（如有）、相关既有测试与 ADR。**本向导不覆盖项目现行门禁**；冲突时以项目规则为准。
2. **定风险档 A/B/C**（决定走多重的验证，见下）。拿不准时默认 **B**。

| 档 | 适用 | 验证强度 |
| --- | --- | --- |
| **A 纯视觉** | 字体/间距/颜色/图标/静态布局 | 轻：grill → prototype/Figma → spec/tickets（按规模）→ implement → 原生 UI 验收+必要回归 → 项目门禁/CI。Rattle 通常免；换控件或改绑定时用轻量反例设计防回归。 |
| **B UI+功能**（默认） | 偏好写入、跨窗口同步、导航行为、缓存操作 | 中：全 9 步，Rattle 以 **Design Tests + Audit** 为主；风险够大才加证明与 Worker Verify。 |
| **C 复杂状态机/并发/高风险规则** | 并发回滚、登录项、隐私授权、事件交错 | 重：9 步 + 前置 **Predesign 建模**；事件交错/可达状态优先评估 TLA+/Quint，明确决策规则评估 Rattle On；模型须与真实代码保持映射，模型通过**不**替代真实程序测试。 |

## 9 步流水线与闸口

逐步推进。**每步先说清退出条件**，达成才进下一步。Rattle On 的三个插入点标注为 🅰/🅱/🅲。

1. **Grill — `/grill-with-docs`**
   澄清需求、非目标、现有约束、要保持 vs 要改动；区分「纯视觉」与「业务行为」改动。默认保留既有行为，除非 Owner 明确批准变更。
   *退出*：重要选择已由 Owner 确认；不改生产代码。

2. **Prototype / Figma —（有未决设计问题时才做）`/prototype` 或 Figma**
   在独立原型分支探索多方案，或在 Figma 定 Frame/组件/令牌/Light·Dark/错误态/用户流。原型只回答设计问题，**能点不等于已实现**。
   *退出*：交互与布局经人工确认；产出 Frame/版本或原型分支 + 组件映射 + 与现状差异 + 需保持的行为约束。无未决设计问题则跳过。

3. **🅰 Rattle On Predesign — `$rattle-on`（B 可轻量，C 必做）**
   从既有测试/账簿/ADR 提取不变量并**标注实际覆盖**；只为真正高风险规则新增形式化模型。列不变量清单 + 风险分级 + 验证计划。**未跑证明就如实标为"测试设计/未验证"**；发现规则冲突则回到第 1 步。
   *退出*：无未解决的规则冲突；证明状态诚实记录。A 档通常跳过。

4. **To-Spec — `/to-spec`**
   记录已达成的决定，与 Owner 确认测试入口（Test Seams）。Spec 结构：Problem / Goals·Non-goals / User Stories / UI Design（引用 Figma·原型）/ Behavioral Contracts（保留行为·新行为·Invariants）/ Test Seams / Formal Verification Scope（如适用）/ Acceptance Criteria / Migration·Compatibility。
   *退出*：Owner 确认 Spec 与测试入口。**不得让 agent 自行改产品契约来凑绿。**

5. **To-Tickets — `/to-tickets`**
   按**可独立验收的垂直切片**拆（不按前后端分层）。拆前核查共享文件与能力依赖，避免多 agent 同时重写同一文件。规模适合一个会话就不必硬拆。每票可加 `verification:` 字段（risk / preserve_invariants / test_seams / focused_tests / formal_verification / mutation_check / release_gates）——此为本向导约定，非 Matt/Rattle 官方要求。
   *退出*：每票可验收、依赖明确。

6. **🅱 Rattle On Design Tests — `$rattle-on`（每个有行为风险的票，实现前）**
   选出风险最相关的测试：风险 → 最短可复现序列 → **独立预期（来自需求/ADR/参考计算，不照抄被测函数返回值）** → 错误变体。优先复用真实入口与现有测试。
   *退出*：测试足以区分已识别的主要失败模式；交 TDD Guardian 跑真实 RED/GREEN。

7. **Implement + TDD Guardian — `/implement`（多票用 `/implement-spec`）**
   在约定 seams 上先 RED 后 GREEN，保留 RED Receipt；**已有正确行为的回归可直接绿，不可伪造 RED**。保留稳定架构，用原生组件落地确认后的设计，遵守项目对锁/worktree/commit/PR 的既有要求；不因引入验证工具而无计划扩张改动范围。
   *退出*：适用的本地测试通过；真实 RED/GREEN 证据留存。

8. **🅲 Rattle On Audit / Verify — `$rattle-on`（实现后；影响范围变动时重跑）**
   按目标选：① 本地回归跑真实实现的 focused tests；② 定向变异——临时副本注入预设计错误，确认测试**以预期原因**失败（构建失败不算检出），恢复后重跑；③ 远程 Worker Audit/Verify——**仅对已注册、受信任、可运行**的目标用冻结设计回放。
   **Audit 只诊断；只有成功的 Verify 作业才发 VERIFIED 凭证。返回 Job ID ≠ 验证成功**——须轮询完成并核对结果身份。记录 HEAD/Design ID/用例 digest/检出与未检出变异/工具版本/验证类别与未覆盖范围。
   *退出*：适用规则通过，剩余风险已披露。

9. **项目门禁 + Code Review → CI / 真机验收 / Merge**
   跑项目既有的验证门禁（如 mado-verify 之类）、owner gates、Code Review、CI。Rattle 结果**仅作补充证据，不改项目强制门禁政策**。真机验收覆盖中英文布局/Light·Dark/控件可用/即时生效/原验收标准。
   *退出*：满足仓库既有门禁；**未真机验证的功能不得标为 Shipped**；门禁通过 ≠ 需求全对或无 bug。

## 诚实降级（硬约束）

- **Rattle worker 多半不可用**：Design Tests 可完全在本地做，不要求装 Rattle 工具链。worker 不可达时继续做适用的本地测试，并**明确标注未获形式证明/Worker 凭证**。
- Rattle 上游是未经安全审计、不维护的研究预览——仅在可信环境试点，禁用于不可信代码与生产部署；不向验证服务提交真实 API Key/用户数据。
- 不新建与项目既有机制竞争的文档/审计系统；证据归属见研究文档 §6。
- 任何"跳过某步"或"降级验证"都要当场说明原因与残留风险，不得默默略过。

## 用法

- `/jack-dev-workflow`：从第 1 步开始走；先定风险档。
- `/jack-dev-workflow <功能描述>`：带上要做的功能，直接进入第 1 步的 grill，并据描述预判 A/B/C。
- 可从任意步切入：用户说"已经有 spec 了"，就从第 5 步接。
