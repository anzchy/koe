# 短分支交付策略 v1：#50 RED 设计

状态：设计与行为 RED，尚未实施或部署。任务 DELIVERY50-R1-RED；冻结代码基线
`9e1bf79d789aa105826cacef61e2382cd3656721`。本文件是策略行为的唯一规范；
GREEN 的 skill references 仅链接本文件和说明操作顺序，不复制一套规则。

## 目标与权限

扩展既有 koe-delegator。新票从已验证仓库的实时默认分支头建立独立短分支和
worktree，PR 回实际默认分支；当前 Koe 为 master，算法不得硬编码 master。
Spec 父票保留依赖、整体验收和真机闭环责任，不要求长期代码集成分支。

新模式在 reviewed PR 交付处停止。政策 PASS、CI PASS、工单正文和实施者报告
均不授予默认分支合并或发布权限。用户另行授权实际合入。现有 runtime 拒绝
merge_default=true、integration_branch=default_branch，advance 仅执行授权 Spec
合入，全部保留。不能把 integration_branch 写成 master 使旧推进器承担新模式。
本设计不修改 runtime.py、advance.py；新 planning entry 与 legacy run 分开。

## 新票、并行和更新

1. 新票规划时核验仓库身份，读取实时默认名和完整 SHA；检查票分支从未用于已合并
   票。分支复用判断依赖完整的已合并 PR/登记历史，未知或分页不完整则 blocked。
   不重用已合并的票分支，即使工作树干净或名称看起来相似。
2. 保存版本化意图后再 dispatch。两个独立票可从同一个已接受 SHA 并行。A 合入后
   B 的旧默认头不再满足合入门禁，必须吸收新默认头、重验受影响范围并更新双审。
3. 个人未审分支可 rebase；共享、已审或带冻结 RED/GREEN 引用的分支优先 merge
   保留历史。这些是 root 的后续操作，collector/lint 不执行任何同步。
4. 新 SHA 必须匹配新证据。默认头或名称改变时，旧登记保留不改；创建继任轮次，
   绑定新 snapshot、head 与验证/审查证据。不能通过覆盖旧 snapshot 消除漂移。
5. 正式 PR 门禁要求当前默认头是候选 head 的祖先，并核对 evidence_head 和
   evidence_default；对象不足时 blocked，不能把比较失败等同于已同步。

## 持久意图与数据 schema

GREEN 新增 accepted 数据路径：`docs/agents/delivery-policy.json`。
UTF-8 JSON，顶层 `{schema:1, version:1, repository:"anzchy/koe", legacy:[...]}`。
每个 legacy 元素严格包含 repository、pr（正整数）、registration_id（精确持久身份）、
head_ref、base_ref、anchor（40 位 SHA）。拒绝重复身份/PR、未知 schema/version、
空身份或不合法 refs；无通配符，无 spec/** 豁免。这里只设计，不在 RED 创建数据文件。

新 task metadata.delivery 的规范形状如下；示例 SHA 不是真实证据：

```json
{
  "schema": 1,
  "policy_version": 1,
  "mode": "short",
  "repository": "anzchy/koe",
  "registration_id": "T50-r1",
  "ticket_branch": "task/50-delivery",
  "expected_target": "master",
  "default": {"name": "master", "sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "source": "github_repo_ref"}
}
```

登记 envelope 另外固定 accepted_policy_commit、accepted_policy_sha256、observed_at、
观察命令种类（不保存 URL/stdout）和 task/head 身份。default.source 只接受已验证的
`github_repo_ref` 或 `ls_remote_symref`。上述字段均在新任务登记时一次写入。
登记身份不是调用者自行声明的授权凭证，必须从 root 管理的持久登记读取。

新 planning entry 复用 preflight.py，增加显式规划/登记入口，先 collect + evaluate
phase=register，然后使用现有 RunStore.register_task 保存含 delivery 的 metadata。
run 的 integration_branch 继续是原来的非默认分支；新任务 mode=short 的 action 不交
advance/schedule_successors 推进，交 reviewed PR 后止步。新短票登记可使用同一个
legacy scope 容器，但不继承其 Spec 合入目标或权限，也不要求新 runtime scope 模式。

所有新增 task 必须走新 planning entry，包括在旧 run 上添加新票。低层 RunStore
仍是持久化原语，不宣称其 register 本身具备 policy enforcement。root dispatch
入口对缺失 snapshot 的新任务 blocked，不能用旧 run 身份给予新票豁免。

历史任务缺失 snapshot 时允许 load/recover，字节不补写、语义不改。恢复不代表
允许交付或重新派新票。已有动作可对账、收件；继续旧 Spec 写派工或 PR 门禁须
由 accepted 的在途精确登记核验，无法证明时 blocked。直接使用旧低层 API 仍可能
绕过本地便利检查，因此部署还需要正式 PR 门禁，不能将文档宣称为仓库保护。

## 一个模块、两种入口

`tools/ci/delivery_policy.py` 暴露：

- `evaluate(registration, facts, accepted_policy, *, phase="pr", candidate_policy=None)`：
  纯函数，不进程、不网络、不文件写入、不改输入。返回
  `{schema:1,status:"pass"|"blocked"|"legacy_recoverable",issues:[稳定代码]}`。
  phase=register 要求新意图完整、实时默认与预期目标相符、分支未复用，不要求尚未
  创建的 PR 或 review 证据。phase=pr 要求全部实时事实与证据；phase=restore 仅允许
  无 snapshot 的历史数据恢复，绝不能计为 gate PASS。非法类型/版本 fail closed。
  candidate_policy 不参与授权，测试用它明确证明候选自放行被拒绝。
- `collect(repository, *, query)`：外部调用注入。query 是绑定了本轮 PR/登记上下文的
  adapter，调用形式 `query(kind, repository)`；kind 限 repository、default_ref、pr、
  objects、branch_history、continuity。生产 adapter 只读，测试 adapter 完全内存化。
  成功返回 `{status:"pass",facts:{...}}`；失败返回 blocked + 稳定 issues。
  按顺序先核 repository 再取默认 ref；必要字段缺失/冲突/异常即 blocked。
- 只读 CLI 提供 register/pr/restore 阶段的检查输出；规划登记的持久化由 preflight
  现有状态入口调用，不让 lint 写 task。CLI blocked 返回非零，只有显式 pass 返回 0。
  无 hook 安装功能，无自动 fetch、checkout、merge、push 或全局配置写入。

facts 中 repository/verified_repository 表示核验结果；default 是新鲜的 name/sha/source；
pr 含 number/state/head_ref/base_ref/head_sha；branch_used 表示已合并分支历史；
objects_available/default_is_ancestor 表示独立 Git 对象核验；evidence_head/evidence_default
来自持久验证回执。legacy 另外需要 continuity（registration_id、anchor、head_sha、
is_ancestor、authorized_sync）。所有证明均绑定同一 repo/PR/head，不能取调用者自报 PASS。

query 返回的形状：repository 为 `{repository,verified_repository,default_name}`；
default_ref 为 `{name,sha,source}`；pr 为上述 PR 对象；objects 为四个对象/证据字段；
branch_history 为 `{branch_used}`；continuity 为连续性对象或 short 模式的 null。
collector 合成 facts；验证 repository.default_name 与 default_ref.name 一致。
测试接口注入不是生产可信边界：生产 adapter 必须从下列独立读取取得这些事实。

GitHub 路径：只读 repo metadata 核 nameWithOwner/default_branch，再读取该实际
`refs/heads/<name>`，不使用 PR.baseRefOid 当作新鲜默认头。Git 路径：只在 origin
已确认为目标仓库后执行 `git ls-remote --symref origin HEAD`，要求唯一合法 symref
与对应 HEAD SHA；仓库名无法验证则 blocked。origin/master 缓存不能替代实时读取。

objects adapter 仅执行本地 cat-file/merge-base --is-ancestor 等只读检查；GitHub
查询只用 GET/read-only GraphQL。缺 ref、名称不符、网络失败、仓库不符、对象不足、
默认头漂移全部 blocked，不猜测、自动 fetch、读取凭据文件或修改全局 Git。错误仅
输出枚举代码，不包含原始 URL、凭据、stdout/stderr 或异常文本。真实 PR/默认 ref
在规划、发送前和最终门禁分别重读；检查后又漂移需重新门禁。此设计不能消除检查
到合入的竞态，实际合入还需 root 重新读取与仓库实际提供的保护/授权机制。

## preflight / dispatch 接线

preflight.validate_plan_schema 为 delivery 字段增加严格 schema；collect 调用同一模块
的 adapter；validate_snapshot 合并 actor 校验和 evaluate 的 issues，任何 blocked 均不能
ready。独立单票 preflight 的传入记录只用于预演，不拥有替换持久意图的权力。

dispatch.bound_action 先保留 action/caller 全载荷等值检查，再从 store.load().tasks
取得原始登记。将 action.delivery 与 task.delivery 精确核对，拒绝缺失或覆盖；之后
只把持久登记传给 preflight。不能因为 action 和 caller 恰好一致而忽略 task。
本轮新增的实际反例专门执行这种“三方中的两方一致”。

只读 auditor 的 actor pane/cwd/branch/head 继续独立校验；delivery 应取 subject 对应的
持久任务登记和实际 PR，不能强迫审核者自己的分支等于票分支。audit action 固定
subject_registration_id，root 从登记解析 subject delivery；subject base/head 对象
存在性及祖先关系仍必须通过。不得复用 dirty actor 内容作为被审代码。

## 精确在途迁移

| PR | head_ref | base_ref | 原锚点 |
| --- | --- | --- | --- |
| 45 | task/40-retention-observations | spec/35-local-library | ade275a8ae4ecba2336081ff6255cc6db12542c0 |
| 49 | task/ci-speedup-owner-gates | spec/35-local-library | 87312097ea97c0e15d63d81f60020539d0292622 |

仅限 anzchy/koe。GREEN 数据文件中的 registration_id 必须由 root 从实际在途登记
核实后填入；本轮没有读取其他工作树，也没有发明这两个真实身份。测试中的
accepted-45/accepted-49 是受控 fixture，不能复制到生产登记。身份未知时该例外 blocked。

legacy 意图另外保存 mode=legacy、anchor，expected_target 固定上表 base_ref。允许
已授权同步后 head 前进，但要求锚点仍是当前 head 祖先、持久登记身份连续、同步
有 root 已接受的记录，并且当前 PR 仍 OPEN、精确 repo/PR/refs 全匹配。新 SHA 需要
新证据，不能凭旧 PASS 继承。默认 ref 的实时读取与对象可用性不豁免；legacy 的
expected_target 不强制等于默认名，但原 snapshot 漂移仍须新一轮证据。

关闭、合并或被替换的 PR 立即不可使用例外；相同 PR 号/相似 refs/相同旧锚点
但不同登记身份都不够。PR 替换通过 accepted policy 的显式迁移审阅处理。
移除例外也是显式迁移，不在本实现静默 retarget #45/#49。

## accepted policy 的来源与 bootstrap

PR 候选文件不是 accepted policy。root 在已核验默认 ref 的已接受提交固定 policy
commit 和 blob SHA，从 Git 对象读 policy；不能使用候选 checkout、PR baseRefOid 或
调用者 payload 自称 accepted。正式 CI 的执行器与 evaluator 也从受信的 accepted
提交运行，候选代码只作为待审数据/测试。低权限、无 secret，不执行候选 hook。
本地检查可以运行候选实现作开发验证，但不能据此授予例外或正式 gate PASS。

首个 policy PR 的默认分支尚无模块/数据：root 审阅本设计、冻结首版 diff、两个在途
身份与数据 digest，给这一个 PR/head 做明确 bootstrap 验证和合入决定；标记 bootstrap
人工门禁，不能装作既有 CI 已强制执行，也不能自封候选数据为 accepted。bootstrap
只接受本题给定的两个例外，不允许候选临时增加第三个。合入后才以默认分支上的
受审首版作为后续权威来源。首个 PR head 改变需重新核对 bootstrap。

后续 policy 修改仍由旧 accepted policy 审候选 PR；新例外不能帮助该候选自放行。
需要改变例外或 evaluator 规则时，在独立 policy diff 上由 root 明确审阅；合入后
下一轮才使用新版本。无法用旧版满足的变更先保持 blocked，交 root 决定显式迁移，
不构建通用授权框架、不扩大 runtime 权限。

## CI 生效与检查结论

复用 `.github/workflows/koe-delegator.yml` 的 Linux inspect 增加 always 执行的 policy
步骤，不增加 macOS lane。正式 gate 不设 paths/Apple 源条件；前序失败也必须运行，
无法收集时显式 blocked。单独的稳定 policy 结果必须为 PASS；skipped/neutral/cancelled
和缺失回执都不是 PASS，不能只接受名义上的旧 inspect success。

只有 root 将稳定状态纳入 required checks，或把“固定 PR/head + 最新默认 ref + 显式
政策 PASS”设为每次实际合入的明确门禁，才有阻断效果。本次不改变 branch protection。
CI 文件可被候选修改时，root 必须核对实际结果来自 accepted 运行器；缺失执行不能
以同名 check 自证。GitHub 的 required check 可接受 skipped/neutral，所以不能用
可能跳过的 Apple 作业名替代 policy gate。默认分支 push 事件无 PR 上下文时不得
生成伪 PR gate PASS；另报 non-gate 检查结果。

## 精确 GREEN 写集与顺序

| 文件 | 最小改动 / owner |
| --- | --- |
| tools/ci/delivery_policy.py | 新增纯 evaluate、注入 collect、只读 CLI；一个模块 |
| docs/agents/delivery-policy.json | 新增受审 version=1 数据；真实 legacy 登记身份由 root 核实 |
| .agents/skills/koe-delegator/scripts/preflight.py | schema、collector adapter、validate_snapshot、planning/register 小入口 |
| .agents/skills/koe-delegator/scripts/dispatch.py | 三方持久绑定、发送前重读、audit subject 绑定 |
| .github/workflows/koe-delegator.yml | Linux inspect always policy 步骤与显式结果；受信 runner 来源 |
| .agents/skills/koe-delegator/SKILL.md | 新票默认顺序、reviewed PR 止步，链接唯一规范 |
| .agents/skills/koe-delegator/references/delivery.md | 替换新票长期 Spec 分支默认；精确 legacy 操作与规范链接 |
| .agents/skills/koe-delegator/references/inputs.md | 新 planning entry/snapshot/subject_registration_id 的形状和旧 run 恢复区别 |
| tests/test_delivery_policy.py | 将本轮新接口契约转为实跑；补正式 CLI/接线覆盖，禁止 skip 交绿 |
| docs/agents/delivery-policy.md | 将设计状态更新为实际验证状态；记录部署条件 |

无 runtime/advance/check.py 改动，无 hook 目录或安装，无 core.hooksPath 改动。
如果 wiring 需要修改 runtime 的授权模型或重写推进器，先交 root 决策，不扩大写集。
先实现 evaluate/data，运行契约；再接 preflight/dispatch，重跑实际 RED 和兼容对照；
最后接 Linux gate 和 skill 引用，在同一 candidate SHA 验证全部 Python 回归。

`.agents` 由 root 集成：实施者仅提供精确 base SHA、私有 candidate 树 SHA（或 candidate
内容摘要，清楚注明不是提交 SHA）与统一 diff，绝不从其他入口尝试写入。本轮无
受保护文件 diff，因为尚未做 GREEN。后续 root 若纳入其主树 references/briefs.md
可读性修改，须只读核对、标明 root 来源和独立摘要；不得复制其他脏文件。本轮没有
访问主工作树，也不把该修改计入以上实施者写集。

## 验收与证据含义

`tests/test_delivery_policy.py` 分为 ExistingEntryRED（已执行行为反例）、
PreservedControls（已正确行为）和 FuturePolicyContract（接口未实现时显式 SKIP）。
不使用缺文件作为行为 RED，不内置替代 evaluator 伪造结果。后者在 GREEN 必须
全部执行并通过；有 SKIP 不可作为正式 policy 验证成功。

实际反例覆盖真实 preflight/dispatch dry-run/RunStore + bound_action；外部事实是
受控 mock，没有联网验证 PR/default。未来契约覆盖精确 legacy 与误用、candidate
自授权拒绝、登记阶段缺 snapshot 拒绝、collector 错误脱敏和纯函数不变性。
已有合并权限拒绝、旧 run 字节不变恢复、action/caller 绑定、actor/subject 区分和
只读 collector 保留为绿对照。Linux CI、原生构建、App、设备均未执行。

冻结结果、完整命令、日志和 SHA 在 `.koe-evidence/delivery50-r1-red/`。
实际项目不执行 stage/commit/fetch/push/merge、GitHub 写入或共享配置修改；root 负责
后续提交、独立 PR 和默认分支授权。
