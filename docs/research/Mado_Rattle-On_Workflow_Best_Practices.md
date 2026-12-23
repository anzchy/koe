# Mado 工程开发 Workflow 最佳实践

**Matt Pocock Skills × Prototype / Figma × Rattle On × P-stack × TDD Guardian × Mado Verify**

- 版本：v1.0（建议稿）
- 日期：2026-12-23
- 适用项目：Mado（原生 macOS 应用）；亦可作为其他 Vibe Coding 项目的参考
- 示例：Settings Page Redesign
- 状态：流程建议，尚未写入 Mado 仓库，也未进行完整 Rattle Worker 实测

## 1. 核心原则

以 Matt Pocock 的 Skills 作为需求和研发管理主线；以 Figma / Prototype 确认视觉及交互设计；以 Rattle On 识别行为风险、设计反例、检查真实实现；以现有 TDD Guardian、Mado Verify 和 CI/CD 作为工程质量约束。

**按风险选择验证强度，而不是每次改动都执行完整形式化证明。**

| 工具 | 职责 | 不应替代 |
| --- | --- | --- |
| Matt Pocock Skills | 需求澄清、Spec、任务拆分、实现 | 产品决策及真实运行验收 |
| Prototype / Figma | 探索与确认 UI、交互和状态 | 正式产品代码 |
| Rattle On | Predesign、反例设计、回放、变异检查及验证证据 | 原生 UI 验收、完整 CI |
| P-stack Formal Verification | 选择适合关键属性的验证工具，建立和维护项目专属 Skill | 形式化工具本身 |
| TDD Guardian | 先 RED、后 GREEN、记录 RED Receipt | 测试方案的风险分析 |
| Mado Verify | Gate Ladder、最终 HEAD 绑定、实现验收与证据记录 | 独立的发布决策、真机验收要求 |

## 2. 推荐的完整 Workflow

```mermaid
flowchart TD
    A["1. /grill-with-docs"] --> B{"是否有尚未解决的设计问题？"}
    B -->|有| C["2. /prototype 或 Figma"]
    C --> A
    B -->|无，设计已确认| D["3. Rattle On Predesign：风险识别"]
    D --> E{"关键不变量需要形式证明？"}
    E -->|需要| F["选择 Rattle / TLA+ / Quint 等工具，建模、验证"]
    E -->|不需要| G["4. /to-spec"]
    F --> G
    F -->|模型发现需求冲突| A
    G --> H["5. /to-tickets"]
    H --> I["6. Rattle On Design Tests"]
    I --> J["7. /implement + TDD Guardian"]
    J --> K["8. Rattle On Audit / Verify（按范围）"]
    K -->|发现缺陷| J
    K -->|通过| L["9. Mado Verify + Code Review"]
    L -->|发现缺陷| J
    L -->|通过| M["10. CI/CD、真机验收及 Merge"]
```

Rattle On 的三个核心插入点：

1. **Spec 前：Predesign**——检验设计规则；高风险时建立模型、证明并冻结设计。
2. **Implement 前：Design Tests**——选择真实测试入口、独立预期及最小反例。
3. **Implement 后：Audit / Verify**——回放真实实现、检查测试敏感性，必要时生成版本绑定的验证凭证。

其中 Design Tests 可以完全在 Mac 本地进行，不要求安装 Rattle 工具链。若远程形式化验证不可用，仍应继续适用的本地测试，并明确标注未获形式证明或 Worker 凭证。

### 2.1 闸口与产物

| 阶段 | 主要产物 | 退出条件 |
| --- | --- | --- |
| Grill | 明确的需求、非目标、现有约束、ADR/GLOSSARY 决策 | 重要选择已由 Owner 确认 |
| Prototype / Figma | Figma Frame/版本，或独立原型分支与设计决定 | 交互和布局经人工确认 |
| Predesign | 不变量清单、风险分级、验证计划；可选模型和冻结凭证 | 无未解决的规则冲突；证明状态诚实记录 |
| To-Spec | Spec、验收标准、测试入口、验证范围 | Owner 确认 Spec 和测试入口 |
| To-Tickets | 可独立交付的垂直切片及依赖关系 | 每个 Ticket 可验收、依赖明确 |
| Design Tests | 风险→反例→真实入口→预期行为的矩阵 | 测试足以区分已识别的主要失败模式 |
| Implement | 原生代码、测试、RED/GREEN 证据 | 适用的本地测试通过 |
| Audit / Verify | 回放、变异测试和可选 Worker Receipt | 适用规则通过，剩余范围已披露 |
| Mado Verify / Review | 现有门禁、最终 HEAD 证据、审查与真机记录 | 满足仓库既有门禁 |
| CI / Merge | CI 结果、Feature Ledger、PR、发布决定 | 按现行仓库规则合并，不偷换验收标准 |

## 3. 示例：Mado Settings Page Redesign

### 3.1 现状及改造边界

Mado 是 Swift 6 + SwiftUI + AppKit 的原生 macOS 应用，Settings 当前有 General、Display、Cache、Screenshots、Updates、About 六个一级分类。

本示例参考此前读取的仓库文件：

- [SettingsPanelWindow.swift](https://github.com/anzchy/mado/blob/main/App/UI/SettingsPanelWindow.swift)：Settings 原生 UI。
- [DisplayPreferences.swift](https://github.com/anzchy/mado/blob/main/Packages/MadoKit/Sources/MadoApplication/Viewer/DisplayPreferences.swift)：显示偏好。
- [UserDefaultsDisplayPreferencesStore.swift](https://github.com/anzchy/mado/blob/main/Packages/MadoKit/Sources/MadoInfrastructure/Preferences/UserDefaultsDisplayPreferencesStore.swift)：偏好持久化。
- [CaptureBarControl.swift](https://github.com/anzchy/mado/blob/main/Packages/MadoKit/Sources/MadoApplication/Capture/CaptureBarControl.swift)：截图助手启停、串行化、失败回滚及重启恢复。
- [CloudRecognitionSettingsGroup.swift](https://github.com/anzchy/mado/blob/main/App/UI/CloudRecognitionSettingsGroup.swift) 与 [TableRecognitionSettingsGroup.swift](https://github.com/anzchy/mado/blob/main/App/UI/TableRecognitionSettingsGroup.swift)：云识别及表格识别配置。
- [AGENTS.md](https://github.com/anzchy/mado/blob/main/AGENTS.md)、[mado-verify](https://github.com/anzchy/mado/blob/main/.agents/skills/mado-verify/SKILL.md)、[Feature Ledger](https://github.com/anzchy/mado/blob/main/docs/feature-ledger.md)：现有工程规则、质量门禁、功能账簿。

开始执行时，以当前 worktree 中对应文件、Feature Ledger 和 Owner 已确认的 ADR 为准；本指南不覆盖现行规则。

将改动分为：

- **视觉/交互呈现**：导航、布局、分组、字号、间距、Dark Mode、文案。
- **业务行为**：持久化、即时生效、跨窗口同步、缓存删除边界、截图助手启停、隐私授权、并发和异常处理。

默认目标是保留既有行为，除非 Owner 明确批准其变化。

### 3.2 Step 1 — Grill with Docs

读取 Feature Ledger、开发计划、架构、设计系统、现有 Settings 实现和相关历史 Issue，澄清哪些设计是必须保持的，哪些是拟改动的。对未决交互进行原型探索，最后回到 Grill 确认决定。

推荐 Prompt：

```text
/grill-with-docs

重新设计 Mado Settings 页面。
先阅读 AGENTS.md、Feature Ledger、现有 Settings 实现、
设计系统及相关 ADR，再逐一讨论：

1. 信息架构、分类、分组及导航是否改变？
2. 哪些现有设置需要保留、合并或移动？
3. 哪些改动只是视觉，哪些会改变业务行为？
4. 持久化、即时生效、跨窗口同步是否改变？
5. 截图助手、云识别、权限控制有何不可违反的约束？
6. 哪些问题必须用原型探索才能决定？

分别列出已确认、待决定、现有约束及明确非目标。
不要直接修改生产代码。
```

### 3.3 Step 2 — Prototype / Figma

两条可选路径：

- **Agent Prototype**：用 /prototype 在独立原型分支探索多个结构明显不同的方案；保留实验分支供后续审阅，不将原型作为正式实现合并。
- **Figma**：确定 Frame、组件、设计令牌、Light/Dark、禁用及错误等状态、用户流程；通过可用的设计集成或导出将设计信息带入项目。

原型回答设计问题，正式生产代码仍需映射到既有 AppKit / SwiftUI 组件。不能因为原型能点击就认定功能已经实现。

交付：
- 确认的 Figma Frame / 版本或 Prototype Branch；
- 组件映射、交互状态及中英文文案；
- 与现有 Settings 的差异；
- 需要保持的行为约束。

### 3.4 Step 3 — Rattle On Predesign

**插入点 A：在已有设计决策与 Spec 冻结之间。**

首先从既有测试、账簿和 ADR 中提取约束，并标注实际覆盖情况；只为确实值得的高风险规则新增形式化模型。

| 示例 ID | 拟保持或确认的不变量 | 推荐验证 |
| --- | --- | --- |
| INV-01 | 切换 Settings 分类不改变显示偏好（导航状态自身可保存） | 回归测试 |
| INV-02 | 已成功保存的偏好在重启后恢复 | 持久化测试 |
| INV-03 | 重复设置相同偏好值不产生额外通知 | 行为测试 |
| INV-04 | 使用同一偏好 Store 的窗口保持同步 | 集成测试 |
| INV-05 | 截图助手在关闭状态启动时不进入实际截图工作；异步启停遵循既有回滚规则 | 模型检验、真实运行测试 |
| INV-06 | 未满足已确认的云识别授权条件时不得上传用户图片 | 形式化准入模型、网络边界测试 |
| INV-07 | 清理缩略图缓存不删除原始图片 | 文件系统集成测试 |

以上是候选验证清单，不是对本次改动自动生效的新产品需求。INV-01 至 INV-03 有现有测试线索；其他规则需结合当前实现、Ledger 及 ADR 进一步确认。

现有测试参考：

- [Issue218SettingsBehaviorTests.swift](https://github.com/anzchy/mado/blob/main/AppTests/Issue218SettingsBehaviorTests.swift)
- [PreferencesPersistenceTests.swift](https://github.com/anzchy/mado/blob/main/Packages/MadoKit/Tests/MadoInfrastructureTests/PreferencesPersistenceTests.swift)
- [Issue1021CaptureQuitSettingsTests.swift](https://github.com/anzchy/mado/blob/main/AppTests/Issue1021CaptureQuitSettingsTests.swift)

对于 INV-06，可从简化的四个布尔条件开始：允许云识别、具有可用密钥、已同意当前服务端授权、主动请求识别。四个条件均满足，才允许进入该简化模型的上传路径；共 16 种输入组合。它只描述用户图片上传的候选准入规则，不替代对测试示例、主机切换、响应延迟、撤权、离线回退等具体行为的确认。简单真值表本身使用普通穷举测试往往已足够。

特别值得进行形式化探索的是截图助手启停中的事件交错、并发等待队列、失败回滚、登录项管理和应用重启恢复。对这一类问题，P-stack 的 /create-formal-verification-skill 可选择 TLA+ / Quint；Rattle On 可用于其中明确、可执行且适合冻结的规则。

推荐 Prompt：

```text
$rattle-on

基于已确认的 Settings 设计执行 Predesign。
区分视觉变化和业务变化；列出不变量及回归风险，
阅读已有测试，避免重复覆盖，明确测试入口。

选择值得形式化验证的关键规则；对选中的规则，
设计规范、独立 Oracle 和 Negative Controls。
若对应远程 Worker 目标已注册且可用，则运行证明并冻结设计。
如未运行证明，明确标为测试设计或未验证。

不要修改产品代码；发现需求或设计冲突时返回 Owner 决策。
```

### 3.5 Step 4 — To-Spec

使用 /to-spec 记录此前已达成的决定，并与 Owner 确认测试入口（Test Seams）。

建议 Spec 结构：

1. Problem Statement
2. Goals / Non-goals
3. User Stories
4. UI Design（Figma / Prototype 引用、组件映射和状态）
5. Behavioral Contracts（保留行为、新行为、Invariants）
6. Test Seams
7. Formal Verification Scope（如适用：模型、冻结 Design ID、工具版本、边界、假设、排除项）
8. Acceptance Criteria
9. Migration & Compatibility

若 Predesign 发现规则冲突，先回到 Grill / Prototype 修订并确认，不得让 Agent 自行改变产品契约以获得绿色证明。

### 3.6 Step 5 — To-Tickets

调用 /to-tickets，按可独立验收的垂直切片拆分，而不是按前端、后端、测试拆层。

示例任务图（以现有六个分类不发生调整为假设）：

```mermaid
flowchart TD
    T1["T1 Settings 容器与导航（含一个可工作的分类）"]
    T1 --> T2["T2 General"]
    T1 --> T3["T3 Display"]
    T1 --> T4["T4 Cache"]
    T1 --> T5["T5 Screenshots / 云识别"]
    T1 --> T6["T6 Updates"]
    T1 --> T7["T7 About"]
    T2 --> T8["T8 集成验收"]
    T3 --> T8
    T4 --> T8
    T5 --> T8
    T6 --> T8
    T7 --> T8
```

以上依赖是示例，拆票前应核查共享文件、业务能力依赖以及相互冲突的改动，避免多个 Agent 同时重写 SettingsPanelWindow.swift。若任务规模适合一个会话，不必为了形式而拆成大量 Tickets。

建议在每个 Ticket 的原有字段（What to Build、Acceptance Criteria、Blocked By）之外增加：

```yaml
verification:
  risk: medium
  preserve_invariants:
    - INV-01
    - INV-03
  test_seams:
    - DisplayPreferencesStore
  focused_tests: required
  formal_verification: not-required
  mutation_check: targeted
  release_gates: existing-mado-policy
```

这些字段是本指南提出的约定，不是 Matt 或 Rattle On 的官方要求。

### 3.7 Step 6 — Rattle On Design Tests

**插入点 B：每个有行为风险的 Ticket 实现前。**

Rattle On 负责选出风险最相关的测试；TDD Guardian 负责确保新增行为或修复测试先失败、再通过，保留 RED Receipt。

以 Display 为例：

| 风险 | 最小观察序列 | 独立预期 | 错误变体 |
| --- | --- | --- | --- |
| 导航产生副作用 | 打开 Settings → 切换分类 | 显示偏好不变 | 将写 Store 绑定到分类切换 |
| 持久化失败 | 设为 Dark → 重建 Store / 重启 | 恢复 Dark | 移除保存操作 |
| 同步失效 | 修改其他共享偏好入口 → 查看 Settings | 显示状态更新 | 删除通知 |
| 重复通知 | 写入与原值相同的偏好 | 不增加通知 | 删除等值判断 |

所有预期来自独立需求、ADR 或参考计算，而不是照抄待测试函数的返回值。

优先复用真实入口和现有测试；对测试敏感性不明确的风险，设计一次最小、可逆的错误变体。已有正确行为的回归测试可以直接为绿，不能伪造 RED Receipt；新增行为或 Bug 修复遵守现有测试先行规定。

推荐 Prompt：

```text
$rattle-on

Design tests only. 针对当前 Settings Ticket，
根据已确认的 Spec、Invariants 和现有测试，
找出最重要的失败模式并写出最短可复现序列。
列明真实测试入口、独立预期结果、拟注入的错误变体、
需要新建或复用的测试及执行命令。

不要修改生产代码；不要为了覆盖率添加重复测试。
完成后交给 TDD Guardian，运行真实 RED/GREEN 流程。
```

### 3.8 Step 7 — Implement + TDD Guardian

用 /implement（或多 Ticket 的 /implement-spec）实施已确认的 Spec。

- 保留稳定的 Swift 架构和业务模块；
- 用原生组件完成确认后的 Figma 设计；
- 在事先约定的 seams 上执行 TDD；
- 对实际行为变化保存真实的 RED/GREEN 证据；
- 保持仓库对重任务锁、worktree、Commit、Issue 和 PR 的既有要求；
- 不因引入验证新工具而无计划地扩张生产代码改动范围。

### 3.9 Step 8 — Rattle On Audit / Verify

**插入点 C：实现后，并在影响范围发生改动时重新执行。**

按目标选择：
1. **本地回归**：执行真实实现的 focused tests。
2. **定向变异检查**：在临时副本中注入预先设计的错误，确认测试以预期原因失败；恢复错误变体后重新检查。构建失败不能算成功检出变异。
3. **远程 Worker Audit/Verify**：仅对已注册、受信任且可运行的实现，使用冻结设计回放全部要求的用例，检查已注册 Mutation，生成相应凭证。

Audit 用于诊断；只有成功的 Verify 作业才能发出 Worker 的 VERIFIED 凭证。提交返回 Job ID 不等于验证成功，应轮询完成并检查结果身份。

建议记录：

- Ticket / Git HEAD / Design ID / Model digest；
- 实现及 adapter 的 hash，映射至待合并版本；
- 用例 digest、数量、结果及 bounds；
- 已检测、未检测的变异及具体反例；
- 工具版本、运行命令、退出码、测得耗时；
- 验证类别（本地测试、模型证明、Worker VERIFIED）及未覆盖范围。

推荐 Prompt：

```text
$rattle-on

Audit 当前 Ticket 的真实实现，回放设计阶段的最小反例，
并在临时副本验证相应 Mutation 能被检测。
如果有已注册的形式化目标和匹配的冻结设计，
执行 Worker Audit / Verify，检查最终 job result。

报告真实测试结果、版本绑定的证据、失败原因及剩余风险。
不要更改已确认的预期，仅为了获得通过而削弱测试或模型。
```

### 3.10 Step 9 — Mado Verify + Code Review

现有 Mado Verify 已具备 Swift、coverage、Xcode 构建、AppTests、Node、Ledger、Diff Check、Design 等门禁，要求最终 HEAD 的证据。继续执行当前版本的 mado-verify、owner gates、Code Review 和 GitHub CI；Rattle On 的结果仅作为补充证据，试点期间不改变强制门禁政策。

注意：
- Mado 既有 TDD Guardian 配置关闭了 Mutation；本指南仅建议针对试点模块做独立定向变异验证，不擅自重开全仓门禁。
- 真实 macOS 验收要覆盖中英文布局、Light/Dark、控件可用性、即时生效及原 Ledger 验收标准。
- 代码与验证记录 PR 的拆分、Feature Ledger 更新与状态升级遵从当前 AGENTS.md；未实际真机验证的功能不得标为 Shipped。
- 工程 Gates 通过不等于所有需求正确或不存在 Bug。

## 4. 风险分级与三套工作流

### A. 纯视觉改动（默认轻量）

字体、间距、颜色、图标、静态布局等。

```text
grill-with-docs → Prototype / Figma → Spec / Tickets（按规模）
→ Implement → 原生 UI 验收 + 必要回归 → Mado Verify / CI
```

Rattle On：通常不需要完整证明；若更换控件或绑定方式，使用轻量反例设计以防行为回归。

### B. UI + Functional Redesign（推荐默认流程）

涉及偏好写入、跨窗口同步、导航行为、缓存操作等。

```text
Grill → Prototype / Figma → Rattle On 风险与不变量
→ Spec → Tickets → Design Tests → TDD / Implement
→ Rattle On Audit → Mado Verify / CI
```

Rattle On：优先使用 Design Tests 和 Audit；风险充分时才增加证明与 Worker Verify。

### C. 复杂状态机、并发和高风险规则

涉及截图助手、登录项、并发回滚、云识别隐私授权等。

```text
Grill → 行为 Prototype / Statechart
→ P-stack 选择形式化工具 / Rattle On Predesign
→ 设计验证 → Spec → Tickets → Design Tests
→ TDD / Implement → Audit / Verify → Mado Verify / CI
```

对事件交错、并发和可达状态，优先评估 TLA+ / Quint；对明确的决策规则和可执行参考模型，评估 Rattle On。形式化模型必须维护与真实代码之间的映射；不能以模型检查通过代替真实程序的测试。代码改变覆盖范围后，重新核对模型、Sync Commit、假设和凭证。

## 5. Mac 本地 + Linux 远程 Worker

| 环境 | 工作 |
| --- | --- |
| MacBook / Mac mini | 原生代码、Xcode、AppKit/Swift Testing、UI 验收、UserDefaults、Keychain、Rattle On Skill 的本地测试设计 |
| Linux x86-64 + AVX2 | Rattle / AnTT、Bazel、形式模型、冻结用例、可移植规则的 adapter、TLA+ / Quint |

建议将重型 Rattle 工具链部署在可信独立 Linux 主机，Mac 只保存 Skill 与 MCP/SSH 配置。官方 Docker 文档要求至少 30 GB 空闲磁盘；示例通过 4 GiB 和 8 GiB 容器内存限制。建议试点服务器配置 4–8 vCPU、16 GB RAM、60–100 GB SSD，具体规格取决于实际负载，不是官方最低配置。

关键限制：

- Worker 仅运行经操作者注册的受信任目标及 adapter，不能自动读取 Mac 本地 worktree。
- 应同步并审核待验证版本，注册设计和 adapter，检查 Worker receipt 的源码身份与本地目标版本一致。
- Linux 不能直接运行 AppKit UI。可在 Linux 生成冻结用例，在 Mac 通过真实 Swift 测试回放；此证据不是 Worker 的 VERIFIED 凭证。
- 不向验证服务提交真实 API Key、用户图片等敏感数据；测试使用独立测试凭据或替身。
- Rattle 上游属于未经安全审计、不维护的研究预览，禁止用于不可信代码与生产部署。可信开发环境中先试点，私有网络或 SSH 优先。

## 6. 证据管理：最小增量

不另建与现有 Mado 机制竞争的文档及审计系统。

| 证据 | 建议归属 |
| --- | --- |
| UI 决策和来源 | Spec / ADR，引用 Figma Frame 或原型分支 |
| 行为不变量和验收 | Spec / Ticket，引用 Feature Ledger |
| 测试源码 | 既有 AppTests 或 MadoKit Tests |
| 正式模型及可重复命令 | 试点后约定的 verification 目录与项目专属 Skill |
| RED/GREEN 证据 | 原 TDD lanes 与 Receipt |
| Rattle 证据 | 按 Ticket 记录结果，关联现有最终 HEAD 验证记录 |
| 真机与 CI 证据 | 现有 Mado Verify、验证记录和 CI |

若未来需要把形式化验证正式纳入 Gate，应另立 Issue/ADR，明确触发条件、预算、失败处理、可信执行环境、版本绑定及回滚，不直接修改全仓策略。

## 7. 落地建议

- **P0：** 在 Settings Redesign 的 Spec/Tickets 中增加简明的 Invariants、Test Seams 与验证范围；对 Display 等有状态的切片先试行 Design Tests。
- **P1：** 针对少量高风险行为实施定向 Mutation 检查，记录额外检出、耗时与维护负担；先不设强制全仓 Gate。
- **P2：** 对截图助手或云识别中确实发生改动的复杂规则做完整形式化验证 PoC，比较 TLA+/Quint 与 Rattle On 的适用性；考虑远程 Worker。
- **P3：** PoC 有证据后，再决定是否纳入项目级 Skill、CI 或现有 mado-verify 的扩展规则。

验收试点价值时，至少记录：真实缺陷或错误变体检出情况、重复测试数量、新增运行时间、维护成本、模型漂移风险、是否存在漏检及误报。不得把作者的历史回溯实验检出率当作 Mado 的未来检出率。

**最终建议：Settings 重设计优先使用 Rattle On 的 Design Tests 与 Audit；仅当截图助手、权限、云识别等高风险业务规则发生变化时，才引入完整 Predesign、Proof 和远程 Verify。**

## 8. 参考资料

- Matt Pocock Skills：[仓库](https://github.com/mattpocock/skills)、[Prototype](https://github.com/mattpocock/skills/blob/main/docs/engineering/prototype.md)、[To-Spec](https://github.com/mattpocock/skills/blob/main/docs/engineering/to-spec.md)、[To-Tickets](https://github.com/mattpocock/skills/blob/main/docs/engineering/to-tickets.md)
- 李笑来 Rattle On：[仓库](https://github.com/xiaolai/rattle-on)、[SKILL.md](https://github.com/xiaolai/rattle-on/blob/main/skills/rattle-on/SKILL.md)、[设计文档](https://github.com/xiaolai/rattle-on/blob/main/docs/DESIGN.md)、[Docker](https://github.com/xiaolai/rattle-on/blob/main/docs/DOCKER.md)、[Self Hosting](https://github.com/xiaolai/rattle-on/blob/main/docs/SELF-HOSTING.md)
- Anthropic：[Rattle](https://github.com/anthropics/rattle)
- Lauren Tan / P-stack：[Create Formal Verification Skill](https://github.com/cursor/plugins/blob/main/pstack/skills/create-formal-verification-skill/SKILL.md)、[Maintain Formal Verification Skill](https://github.com/cursor/plugins/blob/main/pstack/skills/maintain-formal-verification-skill/SKILL.md)、[Statechart](https://github.com/cursor/plugins/tree/main/pstack/skills/statechart)
- Mado：[AGENTS.md](https://github.com/anzchy/mado/blob/main/AGENTS.md)、[mado-verify](https://github.com/anzchy/mado/blob/main/.agents/skills/mado-verify/SKILL.md)、[Feature Ledger](https://github.com/anzchy/mado/blob/main/docs/feature-ledger.md)

> 本文为此前只读仓库分析的工程化整理。风险分级、候选不变量、Ticket 拆分、主机规格及接入顺序均属于建议；未经 Owner 确认不应直接视为项目政策。未安装或运行 Rattle 工具链，未实际测量额外 CI 耗时，未修改项目仓库。
