# 短分支交付策略 v1

DELIVERY50-R5-FLOW-GREEN 候选修复；RED 基线为
`3d840711cef1599891d2954846d32d384cbc05be`。Root 已集成此前接线，本轮只为工作阶段
接点和阶段说明生成新的私有 protected patch；未应用前不宣称实际树全部 GREEN。
JSON 仍是待审候选数据，#50 未 Ready、未建 PR、未部署。
本文件是唯一行为规范，skill references 只说明入口与顺序并链接本文件。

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

候选数据路径 `docs/agents/delivery-policy.json`：schema=1、version=1、repository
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

私有 patch 中，preflight 的 schema/collector/validate_snapshot 复用共享模块；任何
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
不 claim、不注册 listener、不发送 prompt。所有脏文件仍须显式 allowed，真实续轮
修复的脏文件还须属于 write_set。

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

首次 policy PR 的默认提交尚无 runner/data：loader 输出 bootstrap_required、formal=false、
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

always 步骤不是独立 GitHub check：当前仍是 inspect job，加上传收据。本轮不改保护、
hook 或任何现有 PR target。root 只有在明确把“固定 PR/head + 最新默认 + 显式正式
routing PASS 收据”纳入实际合入门禁，或后续配置可靠 required-check/check-result
核验后，才具有实际阻断效力。skipped/neutral/缺失/取消不是 policy PASS；不能只凭
可能跳过的旧作业名，或仅凭 inspect 绿灯判断。root 完整交付门禁仍独立执行。

## 写集、验证与冻结

实际源码写集：tools/ci/delivery_policy.py、docs/agents/delivery-policy.json、本文件，
三个 delivery 测试文件、.github/workflows/koe-delegator.yml。受保护候选仅有
preflight.py、dispatch.py、SKILL.md、references/delivery.md、references/inputs.md，
逐份 base/candidate 内容 SHA-256 与 unified diff 交 root，不在此树应用。
没有 runtime.py、advance.py、check.py、App/包/锁改动；没有 hook/保护安装。

test_delivery_policy.py 原 10 个行为预期和 11 个契约预期保留，契约已取消 SKIP 实跑。
仅修正 action-only Store tasks、legacy collector 对照输入、独立 audit subject 夹具。
新增测试覆盖真实临时 RunStore 生命周期/并行续轮、真实临时 Git 对象、merge checkout、
缺对象、精确 legacy 投影/误用、别名身份验证、accepted blob、自授权拒绝、root 回执
与 CI 路由差异、受信 loader/bootstrap/error 路径。既有 234 项必须保留。

实际树与私有诊断结果分开，见 `.koe-evidence/delivery50-r2-green/handoff.md`。
未应用 patch 时原树入口 RED 仍可能失败，私有镜像 PASS 不能替代实际项目 GREEN。
原生、设备、远端 CI、仓库保护部署均未执行；root 负责受保护集成、独立 forward test、
Opus/Agy 双审、提交和独立 PR。主树 briefs 可读性改动属 root 来源，本轮未复制它或
访问其他工作树。完成本轮后停止写入。

## R4 实景闭环缺口与待修边界（历史 RED 记录）

检查点 `3e5583bcd44f777d16d618b193790cc35da94038` 已由 root 集成五份 protected
patch 和此前要求的 briefs 可读性修改；此前 60 个策略方法、234 个旧技能通过不代表
闭环目标已成立。DELIVERY50-R4-FLOW-RED 仅新增
`tests/test_delivery_policy_repair.py`，本节仅追加实景问题和待修约束，不修改政策实现、
既有测试、workflow、policy 数据或 runtime/advance/check，不宣称 Ready 或已发布。

DP50-F1：默认从 M0 前进到 M1 后，真实同票 predecessor 的同步/冲突修复新轮次仍
因 default_not_in_source 无法登记。新回归先从真实登记开始，再制造同文件 merge
conflict；现状在冲突前、冲突中均 blocked。工作阶段需要允许以真实持久 predecessor
新建轮次，观察 M1、固定当前本地 HEAD，明确标记待同步，才能派实施者完成同步。
旧 snapshot 不得直接变新鲜，初票仍须 tip=live default，伪造/跨票 predecessor 不可
绕过。最终 PR/routing 仍要求已真正吸收当前默认头。

DP50-F2：Draft 的 B1 尚未更新时，本地已解决冲突的 B2 不能登记；Draft 已到 B2、
本地又有 B3 时同样受阻。显式 PR 路径取远端 head 作工作源，导致 fixed_head_changed；
自动发现 PR 路径还会因本地 branch tip 与旧 PR head 不同而 collection_unavailable。
工作阶段必须分别绑定本地 actor HEAD 和已观察 PR source，允许已知远端旧 head 是
本地祖先的同票工作继续；不得把外部重写、分叉或未知对象当成本地领先。最终 root
验收仍必须匹配已发布 source 和新验证回执；CI routing 只能说明实际已发布 source 的
路由/默认关系，不能证明本地未发布提交。有效的旧 published B2 routing PASS 不代表
本地 B3 已交付。

DP50-F3：check_root 在 dispatch 无验证回执时 PASS，加入匹配 verification 后 pr
也 PASS，两个 JSON 完全相同；真实 CLI 同样缺 phase。待修必须保留明确阶段信息，
使消费者不能把工作许可当成最终证明。最小契约是回执 phase=dispatch/pr（规划为
register），最终消费者只接受 pr 阶段的 root policy 结果，并继续执行现有双审、验收
与权限门禁；routing PASS、工作 PASS 都不授予默认分支合入权限。

本回归建议的最小可观察字段为 collector 的 local_head（独立于 pr.head_sha），工作
登记回执的 pending_sync=true，以及 root/CLI 回执的 phase。local_head 是实际本地
固定头，不能用旧 PR head 代替；CI 的 source_head 仍代表真实已发布源。字段断言是
本次 RED 提议的可复核接口边界，不表示生产已存在这些字段。pending_sync 与后续
工作派发断言依赖新轮次登记成功；当前被上游 RED 阻断的部分在证据中标 not_reached，
不计 PASS、不使用 unittest skip 或 expectedFailure 消除反例。

测试仅在自建 TemporaryDirectory 中创建 repo、bare origin 和外部 writer；同步、
冲突、提交、push 都是真实临时 Git 操作，GitHub ref/PR 观察投影自临时 origin，
herdr/listener 为 mock。调用真实 register_plan、collector/evaluator、preflight、持久
RunStore/dispatcher、check_root 和 CLI；没有替代政策算法或手造最终通过 facts。
对照覆盖旧 snapshot、初票 tip、predecessor 伪造/跨票、actor 漂移、远端未知对象与
已知重写、发布后缺/有/损坏证据、CI merge checkout/source 区分及 merge_default 拒绝。
实际计数、subtest 失败事件与未达路径分开记录于
`.koe-evidence/delivery50-r4-flow-red/`，由 root 独立复现、提交 RED 后再安排受限修复。

## R5 候选修复与验证状态

本轮只修 F1/F2/F3：共享模块增加阶段回执和本地/已发布头分离；真实续轮可先做
同步/冲突修复，最终 pr/routing 保持严格。成功与 blocked 政策回执都有 phase；
register/dispatch 为 root_work，pr 为 root_policy，routing 为 routing。bootstrap、
restore、not_applicable 仍为 formal=false/none 非门禁观察，不能通过阶段转换变 PASS。

原 60 方法和 R4 新 12 方法的文件/全部断言冻结，新增保护控制仅在
tests/test_delivery_policy_receipts.py。验证使用实际 Git/RunStore 与注入外部读取，
六组原未到达路径必须真正注册、派发并运行最终阻断断言，不能以 not_reached=0
单独代替派发成功证据；私有观测同时核对六次 work_state=started 与 final_status=blocked。

protected 仅提供当前基线的新候选：preflight.py 的本地头/可信上下文接点、
dispatch.py 的上下文参数传递、三个阶段说明文件；不修改实际 .agents。runtime.py、
advance.py、check.py、workflow、policy JSON、briefs 和被冻结测试均不改。Root 应用后
才进行实际树 GREEN 验证与独立 forward test；私有镜像结果不替代实际树。实际结果、
SHA 与应用请求见 `.koe-evidence/delivery50-r5-flow-green/handoff.md`。

## R6 权限范围契约冲突（RED，待修）

Root 在 `ba90d4af421b15d0e97fef8381fe1c0c195f770f` 已应用 R5；83 个策略方法、
234 个旧技能及独立 forward 演练通过，不代表全量契约无冲突。Root 的完整 Python
312 回归仍有一项失败：旧 diagnostics 断言顶层 permissions 精确为 contents:read，
本功能 flow 的 loader 断言却要求顶层同时有 pull-requests:read，实际为后者。
这是权限位置的契约冲突，当前不 Ready；本节仅记录历史和待修边界，未修改实现。

目标为顶层精确 contents:read，仅 inspect job 显式声明 contents:read 与
pull-requests:read。其他 job 不继承 PR 读取权，任何层级都不得获得 write 权限；
GH_TOKEN 仍仅在既有可信 routing loader step。Apple failure summary、private-only
bundle、runner、strict26 与退出门禁保持原样。新增权限范围测试消费实际 workflow，
同一纯校验用于临时 JSON 正反控制；不执行 workflow，不读取真实 token。

后续 GREEN 由 Root 另行安排，仅调整 workflow 两处权限位置，并校正本功能 flow
测试那一条位置断言为“顶层与 inspect 均精确比较”。必须保存该旧 blob 与具体断言
差异，不能再概称全部冻结 72 方法字节未变。原 diagnostics 断言及其他 83/234 行为
断言继续保持；本轮没有提前修改。证据在 `.koe-evidence/delivery50-r6-permissions-red/`。

## R7A 权限位置最小修复与验证边界

基于 R6 RED `42d7fad993a1e6e07d282c5e70a827a8cb82047c`，本轮由 gpt-imple-1
单独持有该 workflow，只将顶层 permissions 收为 contents:read，并在 inspect job
显式配置 contents:read、pull-requests:read。其余 job 不获 PR 读取权，无 write 权限；
loader body/env/token、Apple 完整 job、步骤、runner、strict26 和退出门禁均未改动。

flow 测试只纠正授权的一个权限位置断言块：顶层 contents-only 精确比较，另加
inspect job 双 read 精确比较。该文件完整旧 blob、精确 AST 及 unified diff 已保留；
18 个 flow 方法及其他 AST 原样。不得称所有冻结测试文件字节均未变；这是明确的
唯一断言例外。permissions 新 11、旧 diagnostics、其他行为断言、policy 和 skill
维持冻结，历史 R6 RED 记录未覆盖。

当前实际树定向 11+1+4、全部策略 94、旧技能 234，以及完整发现中的 306 个纯
Python/mock 用例通过，均 0 failure/error/skip。完整 Python 发现数为 323；另外
17 个用例会真实执行 Swift/clang/codesign 或 App 构建/启动，与本轮原生禁令冲突，
已逐项列为未授权、未运行，而非修改 skip 或以旧结果代替。完整 323 项验证状态
仍为 BLOCKED_NATIVE_NOT_AUTHORIZED，不据局部或纯范围结果宣称全量 GREEN。

本轮不运行真实原生、App 或远端 CI，不授予 Ready、部署或 master 合并权限。
Root 继续负责独立复跑、原生与集成验证及后续 PR/双审。旧 blob、语义差异、原始
日志、17 项未运行清单和所有 SHA 在 `.koe-evidence/delivery50-r7-permissions-green/`。

## PR51 DP51R1-F1：CLI 登记路径 RED（待修）

在固定 HEAD `0538ac0d558c6f11f5959cb29f3c2f0e985024f0`，Root 已报告本机
323/234 通过、PR51 以 Draft 面向 master。Opus 首轮 CHANGES 与 Agy 首轮分别指出
同一个 CLI --store 丢失问题；本轮独立运行真实 dispatch.main 参数入口确认，未把
静态推导当成实测，也未重派模型或修改生产实现。当前评审与 CI 只针对该固定头，
不能作为后续修复头的签字。

当前 main 在 dry-run 分支把 store 置 None，即使传入 --store：持久新模式 task 的
action/caller 同时缺 delivery 时，CLI 误报 ready，而真实派工以 task_delivery_changed
拒绝；若仅 caller 删除或篡改，则真实原因是 action_payload_changed。跨票/未知
动作真实拒绝为 action_not_registered。真实同票 pending_sync 在同步前及冲突中
可由内层带 store 预演和真实派工接手，CLI 反而因 default_not_in_source blocked。

新增 audit 配对显示：合法 subject 与独立 actor 头可预演；错误 subject 对象头已
由现有 preflight 拒绝，但坏 subject 登记指针仍因 CLI 未核 store 而误报 ready，
真实派工以 subject_delivery_changed 拒绝。非法 audit 模式另有内层差异：即使直接
传真实 store，dry-run 仍跳过 if not dry_run 下的 audit-kind 校验而 ready，真实派工
为 invalid_payload blocked。仅修 CLI 构造 store 未必消除这一补充反例。

本轮只新增 tests/test_delivery_policy_cli.py，并追加本节。测试包装实际 executor
仅注入既有 GET/Herdr/listener mock，绝不换成固定 ready；预演逐文件字节、任务、
action 与 revision 不变，无 claim/listener/prompt。真实非法 audit 拒绝会按既有协议
记录 action blocked，单独报告为真实拒绝记账，不混称预演副作用或隐藏为零写入。
无 store 的纯预演兼容、actor 拒绝、真实发送及最终发布/验证门禁保留为配对控制。

后续 GREEN 由 Root 另行授权：显式 --store 时构造 RunStore，无 store 时保留纯预演；
同时核查带 store 的 audit 校验不应因 dry-run 跳过。不得预先改 dispatch.py、旧断言
或生成私有生产 patch，也不扩授权设施。方法/subtest、具体原因、无副作用和未达
路径分别留证于 `.koe-evidence/delivery51-f1-cli-red/`。本轮无 Ready/发布/master 合并。
