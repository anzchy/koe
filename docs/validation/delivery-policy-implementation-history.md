# 交付策略实施历史（归档）

本文件是历史实施记录，不是当前规范，也不是当前验收结论。长期规则只见
[交付策略规范](../agents/delivery-policy.md)。各阶段候选、RED/GREEN、NOT_RUN 和
数字只在原阶段/固定 head 成立；当前动态状态看 PR51 及与该 head 绑定的正式回执。

下方保留旧顶部状态与从“写集、验证与冻结”开始的实施原文。旧文中的私有路径
按当时仓库根相对定位保留，不保证仍可访问，不改成公共绝对链接或可下载附件。
原文中的“本轮”“当前”“尚未”均属于原阶段，不能当作今天的状态或额外授权。
归档引文中的“本文件”指原规范页面，不指本历史页。

## 归档的原顶部状态

DELIVERY50-R5-FLOW-GREEN 候选修复；RED 基线为
`3d840711cef1599891d2954846d32d384cbc05be`。Root 已集成此前接线，本轮只为工作阶段
接点和阶段说明生成新的私有 protected patch；未应用前不宣称实际树全部 GREEN。
JSON 仍是待审候选数据，#50 未 Ready、未建 PR、未部署。
本文件是唯一行为规范，skill references 只说明入口与顺序并链接本文件。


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


## PR51 F1 CLI 候选与规范分离阶段的边界

本阶段基于 RED 6434af43c69de5e2f89cabfc0b76a53dc32c1cf2，仅为 protected
dispatch.py 两处接点生成私有候选：main 保留显式 store，以及带 store 的 audit
模式检查覆盖预演。实际 protected 文件由 Root 集成，私有加载验证不等于实际树
GREEN；当阶段结果保存于 `.koe-evidence/delivery51-f1-cli-green/`。

Root 简报提供的旧 0538 CI 为：Kit 215、Probe 180、Python 323、skills 234，在
26.7.3 通过；bootstrap 仍是非正式观察。这些旧头数据不代替本候选或未来修复头
的新 CI/本机验证。未来双审须带各自原问题，Opus 需补全 receipt 测试的阅读范围。

S2 verification 字段加固与迁移豁免只保留为审查建议，不是本阶段生产改动或授权。
本阶段没有扩展 #45/#49 例外数据，没有替用户合入、发布或启用政策。

## PR51 F1 唯一测试契约例外对齐阶段（6434 工作树）

Root 已按前阶段全部 base/candidate/blob 哈希实际应用 dispatch.py 两处最小候选，
内容 SHA-256 为 d2eb5d4b686e4b4f43f7aacb9760cd5f58e21e952ae95b7962bc609b078318f2；
Git HEAD 仍为 6434af43c69de5e2f89cabfc0b76a53dc32c1cf2，生产改动由 Root 持有。
Root 当时实际 CLI8+receipt11 为 18 PASS/1 error，唯一 error 是更早正确绑定拒绝后，
冻结测试仍索引 preflight；没有断言失败或 skip。

本阶段经 Root 明确批准，仅调整 audit subject 方法的 bad_head 小片段：原
delivery_source_mismatch 检查改为显式无 store 的纯预演，仍严格要求 blocked；
同一输入增加带 store 检查，严格要求 blocked/退出1/action_payload_changed、无
preflight，并保持账本与外部零副作用。没有伪造诊断、延迟生产检查或允许任意结果。
合法 actor/subject 头分离及原 bad_pointer 的预演/实发拒绝均在原方法中实际到达。

该阶段实际 CLI8+receipt11 为 19 PASS、0 failure/error/skip；策略102、skills234也
实际通过。CLI方法数仍8，其他7方法、所有 helpers 和该方法其余断言字节保持；
唯一例外的完整旧 blob、精确 AST/unified diff 与新旧 SHA 保存于
`.koe-evidence/delivery51-f1-test-parity/`，不能称所有102测试文件完全字节冻结。

长期规范顶部指针同时泛化为：启用状态看实时默认 accepted runner/data，验证与
发布状态看相应 PR 和绑定 SHA 回执；PR51只作为首次实现的历史定位。其余规则、
legacy、bootstrap、权限和迁移顺序未变，先前被移动历史原文仍完整保留。

该阶段纯314的原始执行结果以同阶段回执为准；完整发现331仍有17个真实原生用例
在本轮禁令下未运行，不声称 Root 完整331已经执行。Root 将另做完整331与独立
前向验证后固定最终 GREEN 并复审，不用旧0538签字或CI替代新证据。本阶段仍为
PR51 Draft，不授予 Ready、部署、提交/推送或 master 合并权限。
