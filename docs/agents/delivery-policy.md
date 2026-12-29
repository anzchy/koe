# 短分支交付策略 v1

本文件是唯一长期规范，定义策略要求与运营门禁；不记录某一轮候选或 CI 的动态
验收状态。是否启用以实时默认分支的 accepted runner/data 为准；验证与发布状态以
相应 PR 及绑定 SHA 的正式回执为准。首次实现 PR51 的实施过程、阶段数字与旧证据
见[历史实施记录](../validation/delivery-policy-implementation-history.md)。

## 交付模式与权限

新票从已验证仓库的实时默认头建独立短分支/worktree；PR 回实际默认分支。
Koe 当前 master，代码实时读取名称，不用 master 冒充发现结果。不复用已合并票分支。
Spec 父票继续管理依赖、整体验收、真机闭环，不强制成为长期代码集成分支。

两个独立票可从同一已接受 SHA 并行；A 合入后 B 的旧 snapshot 仍阻塞。Root 先从
真实持久 predecessor 登记新轮次，观察新默认并固定本地头；未吸收新默认时以
pending_sync=true 接手同步或冲突修复。最终必须真正吸收新默认、匹配新 SHA 证据，
旧 snapshot 不覆盖，工作许可不等于最终交付。
个人未审分支可 rebase；共享、已审或带冻结 RED/GREEN 引用时优先 merge 保历史。
策略/collector 不执行这些操作。默认名漂移不得静默 retarget，需 root 明确迁移。

新模式交到 reviewed PR 即止。runtime.py、advance.py 保持原样：merge_default=true
与 integration_branch=default_branch 仍被拒绝；advance 仅执行授权 Spec 合入。
新模式不交给旧推进器自动合入默认分支。CI PASS、政策 PASS、工单或实施者报告
都不授予合入/发布权限。实际默认分支合入继续由用户另行授权。

## 阶段化保证，共用纯判定

`tools/ci/delivery_policy.py` 的 evaluate 是纯函数，无 IO、不改输入。通过明确 phase
调用同一组 refs/默认事实/对象/例外判定，输出稳定 issues，不输出原始 URL、凭据、
stdout/stderr 或异常文本。

| phase / assurance | 核验范围 | 不具备的保证 |
| --- | --- | --- |
| register / root_work | 初票 branch tip=live default；真实续轮可 pending_sync | 尚无实现/审查证明 |
| dispatch / root_work | 持久意图、固定 local_head、新鲜默认、已知 published→local 祖先关系 | 工作许可，不代表最终交付或合入 |
| pr / root_policy | 以上条件及持久 verification 回执的 head/base 新鲜绑定 | 双审、完整验收与权限仍走现有 root 门禁 |
| routing / routing | GitHub 实际 repo/PR/refs、Git 对象关系、accepted 路由规则 | 不读取或证明本机 RunStore、双审、设备或 QA 执行 |
| restore / none（CLI，状态 legacy_recoverable） | 历史记录可加载，不补写 | 不是政策 PASS 或新票豁免 |

root 完整交付必须同时满足 phase=pr、assurance=root_policy、status=pass、匹配已发布
source_head/base_sha，以及原有 verification/双审/验收和独立权限门禁。工作阶段结果
不得冒充最终结果。check_root 的最终分支使用 is_final_policy_pass 明确核验阶段、
保证类型及 task head/base；无效 phase 固定为 invalid/invalid_phase，不回显任意输入。
较弱的 routing PASS 不能替代 root_policy 或完整交付门禁；CI 不要求上传私有账本。

## 数据与不可变规划

版本化策略数据路径 `docs/agents/delivery-policy.json`：schema=1、version=1、repository
为 canonical `anzchy/koe`，包含 root 给定的 repository_id/node_id 和精确 legacy 数组。
legacy 元素为 repository/pr/registration_id/head_ref/base_ref/anchor；拒绝重复身份/PR、
非法 ref/SHA/版本；没有 spec/** 通配豁免。参数 accepted_policy 是内部注入 seam，
不是信任来源：公开 CLI 不接受候选 --policy，正式入口从实时默认 Git 对象装载数据。

task metadata.delivery 例（示例 SHA 不是证据）：

```json
{
  "schema": 1,
  "policy_version": 1,
  "mode": "short",
  "repository": "anzchy/koe",
  "registration_id": "run50/T50",
  "ticket_branch": "task/50-delivery",
  "expected_target": "master",
  "default": {"name": "master", "sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "source": "github_repo_ref"},
  "starting_point": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "fixed_head": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}
```

新 run 使用现有可扩展 scope，另固定 `delivery_policy:{"schema":1,"version":1}`。
原 integration_branch 字段仍为非默认的 legacy scope 标识；无需因此创建长期代码
分支，也不允许把它改成 master 绕过授权。runtime 存储与权限模型不改。

新 planning entry 是 preflight.py --register INPUT --store RUN。INPUT 含 task_id、
metadata（现有 issue/attempt/head/base/source）、可选 predecessor。入口实时观察
repo/default/branch，对 accepted 数据调用 plan_task 后用既有 register_task 保存 snapshot。
默认 source 是 github_repo_ref；判定也认可已验证的 ls_remote_symref 观察，当前生产
adapter 采用 GitHub repo/ref GET。origin/master 缓存和 PR.baseRefOid 均不算新鲜证明。

初票的实际本地 branch tip 必须等于 live default；不要求 PR 或 review。实现/整改
续轮提供 predecessor：同票、同 branch、同原目标、同原始 starting_point，登记新的
fixed_head 和 default snapshot，保存 continuation_of/origin_registration_id；旧记录不动。
PR 若已出现，两个工作路径（显式/发现 PR）都核 OPEN、refs、对象及实际发布头；
已发布旧头必须是本地头的祖先，才允许真实续轮在未发布本地修复时继续。初票仍以
实际 branch tip 校验起点，切入实施前仍须通过 actor 工作树身份/头检查。最终 pr
阶段必须已有 PR，且已发布 source 必须等于该轮 fixed_head，不能用本地新头代替。
新 snapshot 只写新任务，不用调用者 payload 覆盖旧任务。入口返回 accepted_commit/
policy_sha256 供当次命令回执留证，snapshot 本身保存政策版本与观察来源。

历史 run 不自动升级或补字段。无 snapshot 的历史记录仍可恢复；旧 run 新建普通票
必须新模式 pin，不能把“缺失”变成新票豁免。已核实精确 legacy 可在旧 run 上继续
授权轮次；后继通过真实 predecessor 链回到 accepted 原登记，不改旧账本。
低层 RunStore.register_task 仍是存储原语，不是新的安全边界；直接调用低层 API
不能声称经过规划策略。正式 CI 路由与 root 显式门禁提供独立兜底，不夸大覆盖。

## Root 接线与实际回执

preflight 的 schema/collector/validate_snapshot 复用共享模块；任何
收集失败明确 blocked。纯 validate_snapshot 可对受控短分支输入做规则预演，缺省
只能使用无例外的 v1 规则，不能产生正式 accepted 证明；实际 collector 必须读取
默认提交上的 accepted 数据。

dispatch 保留 action/caller 全载荷相等检查，再核 task 的持久 delivery。action 与
caller 一致但覆盖 task 仍被拒绝。实际发送前再次 collect，根本意图从 task 解析。
new-mode task 缺 snapshot blocked；不自动修补。resolve_registration 对新轮次核实
实际 predecessor 链、同票/branch/origin/starting_point；低层存储不是新安全边界，
未知任务不能复制 accepted 身份或 payload.continuation_of 冒充真实续轮。

Root 从真实 RunStore 向 collector 的 task_context 参数注入登记，payload 中的
_delivery_context 被拒绝。preflight --plan FILE --store RUN 可做有登记的工作预检；
仅 JSON 的预演不能取得 pending_sync 权限。实际 dispatcher 传入真实上下文并在
发送前重读事实；显式提供 store 的 dispatch dry-run 也核三方绑定并使用真实登记，
不 claim、不注册 listener、不发送 prompt。命令行显式提供 --store 时，main 必须构造该已有 RunStore 并原样传给 executor，
不能因为 --dry-run 丢失持久登记；只有无 store 的纯预演使用 None。真实发送缺
store 仍拒绝。带 store 的 audit-kind/read_only/write_set 检查也覆盖预演，非法
预演在 claim、blocked 记账、listener 或 prompt 前拒绝；真实非预演拒绝保持原
blocked 记账协议。无 store 纯预演不能访问未绑定 action，也不成为持久绑定证明。
所有脏文件仍须显式 allowed，真实续轮修复的脏文件还须属于 write_set。

只读 audit 固定 subject_task_id/subject_delivery，使用 subject 对应的持久任务、PR
和对象事实。actor 的 pane/cwd/branch/head 仍独立检查；actor B 不能代表 subject C。
不读取 dirty actor 内容作被审代码，不触发构建或写操作。只读 subject 绑定其固定
已发布对象头，不能因为 subject checkout 的当前 HEAD 不同而改成工作头。

最终入口：

```sh
python -B tools/ci/delivery_policy.py --cwd REPO --store RUN --task TASK --phase pr
```

check_root 从真实任务登记读取意图；verification_bindings 读取既有 reports[] 中被
path/sha256 固定的 root 门禁 JSON，其 verification.verdict=PASS、unresolved=[]，
pr/attempt/head/base 必须匹配该任务。报告必须位于 source.cwd/.koe-evidence，拒绝
路径逃逸和目录内 symlink。读取的是已存在的验证回执，不建立新证据服务，不把
CI 的 source/default 观察当作 QA 执行证明；执行者身份、双审和检查正执行数仍由
现有 root 流程审验。变更 head/base/回执字节后旧报告不再满足政策新鲜度。

## 实时 collector 与对象关系

collect(repository, query=...) 注入外部读取。query(kind,repository) 的 kind 固定为
repository/default_ref/pr/objects/branch_history/continuity。collect 仅收集；evaluate
才给策略结论。schema/调用失败只返回稳定错误代码。生产 GitHubQuery 只执行 GH
GET 与本地 rev-parse/cat-file/merge-base/show 等只读命令，不 fetch 或改配置。

仓库必须核实 id=1508416771、node_id=R_kgDOWeidAw、full_name=anzchy/koe；旧别名
anzchy/getseed-app 仅在同一 API 身份事实下接受，不泛化别名。runtime/advance 不改。
实时默认名来自 repo metadata，再独立读取实际 refs/heads/<name>；PR source 来自
实际 PR。branch_history 读取完整分页的已关闭 PR 判断已合并分支复用，缺页/错误
则 blocked。未创建 PR 时允许从本地固定票分支继续。

facts.source_head 是 PR 源 SHA（无 PR 时是固定本地票分支 tip），不是 checkout HEAD。
checked_commit/checked_parents/checked_tree 只记录 CI 合并测试 checkout 的观察；
即使合并测试提交包含新默认头，source 未吸收它仍 blocked。short 模式独立检查
默认头是已发布 source 的祖先（pr/routing）。工作阶段另读 local_head、branch_head、
local_branch、local_default_is_ancestor/local_base_is_ancestor、published_is_ancestor_of_local；固定本地头
并独立保留 pr.head_sha/source_head。只有实际存储解析的真实续轮可在本地未吸收
默认头时 pending_sync；旧 snapshot 漂移、未知对象、非祖先远端重写仍 blocked。
缺默认/source/base/anchor 对象或浅历史不足均 blocked。
collector 不自动补对象，既不猜测，也不依赖本地 remote-tracking 缓存。

legacy 的 base_sha/base_is_ancestor 来自实际 legacy 目标分支，anchor 连续性单独核实；
不强加 short 的默认祖先条件。facts.continuity 的 authorized_sync 是旧契约兼容字段，
生产只由 accepted 原登记 + 独立 anchor 祖先查询计算，含义是连续历史证明，绝不是
调用者授予同步/合入权限。输入布尔值本身不是生产证明。default 漂移可作说明，
legacy 验证基线与回执绑定实际 legacy base，不借用 default SHA 代替。

## 精确 legacy

| PR | registration_id | head_ref | base_ref | anchor |
| --- | --- | --- | --- | --- |
| 45 | koe-p2a-c2-c5/C5-40-PREP-RED-NATIVE-R1 | task/40-retention-observations | spec/35-local-library | ade275a8ae4ecba2336081ff6255cc6db12542c0 |
| 49 | koe-ci-speedup-20261228/CI-SPEEDUP-R1-RED | task/ci-speedup-owner-gates | spec/35-local-library | 87312097ea97c0e15d63d81f60020539d0292622 |

身份由 root 对旧 run_id/首次实施 task 核实提供。legacy_view 精确解析旧 run/task 与
source.branch，存在 PR 登记时也核对；只读投影，不回填旧文件。继续新轮次必须
追溯实际 predecessor。CI 按 accepted 数据与实际 PR/refs/anchor 独立投影路由身份，
不宣称持有本机登记。未知第三任务、相似 refs、不同 PR 或复制身份不能借用。
关闭/合并/替换 PR 不可复用例外；新源 SHA 必须匹配新证据。移除或替换例外必须
显式政策迁移审阅，不在本实现 retarget #45/#49，也不授予同步/合并操作权限。

## 可部署的 accepted runner 与 bootstrap

Linux inspect 的 always 步骤是受审 workflow 中的标准库 Python loader：

1. 使用 GitHub event 文件与 GH_TOKEN（github.token；contents:read、pull-requests:read）
   做 GET，核 repository identity、实时 default ref 和实际 PR；event 的 head/target
   与实时 PR 不符则阻塞。无 PR 的 push/dispatch 事件输出 not_applicable，非 PR gate。
2. checkout fetch-depth=0；setup 显式 fetch 实时 default、PR source、实际 base SHA。
   仅在 CI setup 使用临时进程环境中的 HTTP header 鉴权，不保存 token/config；
   origin 必须是已核实名的 GitHub URL。collector 本身始终只读。没有对象则阻塞。
3. 从独立读取的默认 SHA 用 git ls-tree/show 提取 runner；不运行候选 checkout 的
   Python。以 Python -I -B 在 RUNNER_TEMP 运行该 accepted blob，隔离候选 import path。
   runner 再独立读取实时 repo/PR/default，核自身字节匹配该默认提交 runner，并从
   同提交装载 policy。候选 JSON 的新例外无权影响本 PR。
4. 输出并上传 routing 收据：status/assurance/formal、accepted_commit、runner/policy
   SHA-256、source_head、observed_default 及 checked merge commit 观察。失败非零；
   不输出原始工具错误/URL/凭据。收据丢失不能视为通过。

若首次 policy PR 的默认提交尚无 runner/data：loader 输出 bootstrap_required、formal=false、
assurance=none、固定的观察 source/default，作为明确非正式门禁状态；退出 0 只表示
成功报告“尚未部署”，绝不称为 policy PASS，也不使用 continue-on-error。候选行为
测试仍正常执行并可失败，root 无需先绕过既有 CI。只有两份文件都缺失才 bootstrap，
部分部署、对象不可读、runner 不匹配、收集失败均为 blocked/非零。

root 必须对固定候选 head/diff、两个给定 legacy、候选测试证据做人工 bootstrap 复核，
另行决定实际合入。合入默认后才使用 accepted runner/data 运行正式 routing gate。
后续政策修改受旧 accepted 规则检查；新例外不得帮助候选自己放行。需要不兼容迁移
时明确 root 审阅，不构建签名服务、远端账本、token 系统或新授权框架。

loader 所在 workflow 也属于受审变更；root 必须核对固定 head/diff 中 loader 的执行与
收据来源。候选修改 loader 时不能用自身产生的收据替代该审阅。收据是可复核的
运行结果，不是签名或不可伪造的执行证明。

always 步骤不是独立 GitHub check：它属于 inspect job，并上传收据。本规范本身不改变
保护、hook 或任何现有 PR target。root 只有在明确把“固定 PR/head + 最新默认 + 显式正式
routing PASS 收据”纳入实际合入门禁，或后续配置可靠 required-check/check-result
核验后，才具有实际阻断效力。skipped/neutral/缺失/取消不是 policy PASS；不能只凭
可能跳过的旧作业名，或仅凭 inspect 绿灯判断。root 完整交付门禁仍独立执行。

## 首次启用前的运营门禁

Root 采用保守顺序：先收口实际在途工作，再准备用户明确批准的 checkpoint，
最后启用策略。缺少任一项明确批准或核验时保持待启用/blocked，不能因脚本存在、
普通 PASS、工单正文或代理报告而推导政策已启用。

1. 核对当前在途 PR、refs、登记身份与连续历史，按既有授权收口。此步骤不静默
   retarget #45/#49、不扩展它们的数据或迁移豁免；未获合入/关闭授权的工作不代办。
2. 准备用户批准的 checkpoint：明确实际 repo/ref/SHA、在途收口结果和已验证范围，
   在既有记录中留证并读回。checkpoint 准备或政策 review 不替用户合并默认分支，
   不凭这些文字创建发布权限、额外例外或新的授权服务。
3. checkpoint 顺序明确后，按上述 accepted 来源/bootstrap 条件核对固定候选和
   实际运行结果，再由 Root 安排启用与正式门禁。bootstrap/非正式观察不充当正式
   policy PASS；required-check 或 root 明确门禁的部署条件仍须分别满足。

上述仅是首次启用前的运营顺序，不改变 runtime/advance 的合并权限，也不授予
当前 PR Ready、部署或 master 合并。verification 字段加固和额外迁移豁免不在
该顺序中自动生效；独立建议与当时处理范围见历史记录。
