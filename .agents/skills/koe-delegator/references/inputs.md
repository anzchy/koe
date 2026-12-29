# 输入形状与轮次

首次初始化运行、登记任务或生成派工载荷时读本文件。下列形状中的仓库、路径、身份和完整SHA用现场值替换，不当作验收证据。生成task/attempt使用英文字母开头、最长64字符，兼容运行和报告工具。

## 初始化

runtime.py --store RUN init --input FILE 接受以下JSON。

```json
{
  "run_id": "koe-p1",
  "scope": {
    "repo": "anzchy/getseed-app",
    "spec": 10,
    "issues": [16, 17],
    "integration_branch": "spec/10-swift-core",
    "default_branch": "master"
  },
  "authorization": {
    "merge_spec": true,
    "close_tasks": true,
    "merge_default": false,
    "device": false
  }
}
```

权限来自用户当次指示，不由示例授予。device=false不能把必需真卡条件标通过。用户暂停优先于旧完成事件。

## 任务

register输入task_id及metadata。metadata含issue/attempt/base/head/source/status，后续门禁需pr/required_ci/required_checks/required_criteria/reports。source含session/pane/terminal/cwd/branch。生命周期使用status，不另写phase。register缺省status为pending；显式值仅接受pending、ready、dispatched、working、inflight、paused、blocked、done、completed、failed、cancelled、superseded。自动后继仅考虑pending/ready，其他已知状态会列出跳过原因；遗留缺失或未知状态明确阻塞，不会静默标完成。

固定身份及版本不可变，新提交使用新轮次task_id。update_task不能直接写superseded，旧轮次须经受控取代入口保留证据与历史。受控update_task可补PR/报告/检查配置，使用expected_revision防覆盖；在途dispatch配置不能改。

required_ci是实际CI名称的非空列表，同名全部必选记录都须成功；非必选条件作业可SKIPPED，但不算通过证据。required_checks为独立检查ID，required_criteria把验收ID映射为automatic/manual_observation/device。reports记录相对source.cwd中.koe-evidence的path和文件sha256。

## 派工

dispatch.py --payload FILE --store RUN --owner UNIQUE_ID。每次执行实例用新owner。

必填task_id/action_id/event_id/thread/marker/brief_file/pane/terminal/cwd/branch/head/write_set。thread是delegator UUID，head是actor工作树真实HEAD，marker单行唯一。

可选字段省略时使用缺省；显式null或错误类型会在登记前被统一schema拒绝。session为字符串，thread为UUID字符串；工具、产品和路径集合为字符串数组，owners/other_writes为字符串数组映射，构建标志为布尔。旧已登记的坏配置或简报失效会落为发送前blocked，不阻塞健康同批。

可选session默认koe。write_set用Git路径或受控glob。shared_files列包清单/工程/资源，owners把每项映射到唯一task_id列表，other_writes列其他在途写集。required_products列所需本地产品，如KoeDownload；required_tools列命令名。

Apple源或工程改动自动要求构建能力。未在实施者权限内证实能力时明确build_executor=delegator，正式构建仍是后续必验，不因转交而通过。

## 只读审核

动作kind=audit，走同一execute_dispatch。除actor的必需身份/事件/简报字段外，载荷包含以下内容。

```json
{
  "read_only": true,
  "write_set": [],
  "read_strategy": "git_objects",
  "subject": {
    "cwd": "/repo/worktrees/candidate",
    "base": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "head": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  }
}
```

actor与subject各自校验。subject版本须存在且有祖先关系；只读审核不触包构建、不沿用脏文件作被审代码，不用假写集绕过预检。

## 交付和证据

handoff字段为schema/task_id/attempt/base/head/source/write_set/checks/acceptance。write_set为path/sha256列表（删除为null），checks含id/status/command参数数组/exit_code/evidence相对路径/sha256，acceptance含范围与required/satisfied/pending。

expected来自delegator登记和独立检查，含同身份、write_paths、非空required_checks、trusted_checks、acceptance_scope及required_acceptance。trusted_checks额外有task_id/attempt/head/status/executed/skipped，PASS须正执行数和零跳过。不能从实施者PASS反填独立回执。

check.py --task-id/--attempt生成可信检查回执。证据限目标仓库.koe-evidence；公开摘要不含原始命令、个人路径、设备标识和凭证。

## 收件和推进

新dispatch注册listener时绑定--run-store。root收到事件后先验证报告，再用runtime.accept_event保存事件和下一动作，之后listener ack才可成功。旧未绑定监听保留兼容，不能据此跳过新运行的状态契约。

advance.py --store RUN --task ID只读预演，--execute才领取当前授权Spec动作。合入读回、留证关票、核后继状态及已有预约，不能重复扇出。blocked/uncertain返回非0且不计completed；外部不明须对账。没有后继配置时明确阻塞，不静默声称全任务完成。

## 受控恢复

动作blocked与uncertain分开处理。只读schedule配置修好后，推进器重新校验配置再恢复；同批健康后继可先执行，仍有错误则结果保持非零。重复推进不会重新派出已登记的健康后继。

派工在发送前被预检或监听注册阻断时，先修好并重新核对真实来源及活动。只有确认未发送且日志仍在发送前，才能用resume-blocked；遇sending/sent或是否送达不明必须先做外部送达对账，不能借本地恢复重发。每次恢复用新owner。

```sh
python3 -B .agent/skills/koe-delegator/scripts/runtime.py \
  --store "$KOE_RUN" resume-blocked --action "$KOE_ACTION" \
  --input "$KOE_READBACK" --revision "$KOE_REVISION"
```

readback输入包含evidence对象。必填action_id、kind、outcome（not_applied）、source（只读或已确认未发送的本地恢复为runtime；外部送达对账为herdr/codex，merge/comment/close_issue为gh）、observed_at（实际正有限时间且不早于claim）、attempt_number、definition_sha256。后两项从当前实际动作和definition_digest取得；同一action的旧证明不适用于后续尝试。不得从代理PASS推造对账凭证。

若配置或版本必须换轮次，先登记同issue的新task，用supersede-blocked --replacement-task NEW_TASK和同样的未发送证据安全取代旧blocked动作。历史保留，原定义不改，未能证明未发送的动作不能取代。随后让推进器重新选择后继。

外部not_applied对账只授权紧接的一次新claim。claim产生递增attempt_number并消费该授权、清旧result；新发送意图带本次attempt。再次发送不确定必须取得该次新证据，不得重复使用上一轮not_applied。

## 送达对账与换轮次命令

代理等待权限时，不回答权限、不重新派发。若当次真实读回证明简报已送达，用applied完成送达动作，继续等待任务报告。该入口不代表实施或验收通过。

```sh
python3 -B .agent/skills/koe-delegator/scripts/runtime.py \
  --store "$KOE_RUN" reconcile --action "$KOE_ACTION" \
  --outcome applied --input "$KOE_READBACK"
```

当次已证明not_applied，而旧终端或监听事件不能复用时，登记带新event_id和现场来源的新轮次，再受控取代。supersede-action支持符合证据条件的blocked、uncertain或已对账未送达的pending；pending换轮需要比现有重发授权更新的未送达读回。确认已送达的动作不能改称not_applied。

```sh
python3 -B .agent/skills/koe-delegator/scripts/runtime.py \
  --store "$KOE_RUN" supersede-action --action "$KOE_ACTION" \
  --replacement-task "$KOE_NEW_TASK" --input "$KOE_READBACK" \
  --revision "$KOE_REVISION"
```

supersede-blocked保留兼容别名。旧任务没有任何动作或事件、坏配置尚未登记时，使用supersede-task替换；输入包含旧task_id及evidence，其中task_id与旧任务相同，outcome为not_started，source为runtime，observed_at为真实正有限时间，task_sha256为task_digest对当前完整metadata的摘要。有工作流活动时不得使用该入口。

```sh
python3 -B .agent/skills/koe-delegator/scripts/runtime.py \
  --store "$KOE_RUN" supersede-task --replacement-task "$KOE_NEW_TASK" \
  --input "$KOE_UNSTARTED_READBACK" --revision "$KOE_REVISION"
```

更换轮次后重新核对原生依赖并推进原前置任务；历史事件和动作定义不改。安全取代失败时保留具体原因，不通过直接写status或改运行文件绕过。

## 新票 planning entry（v1）

唯一规范为 [delivery-policy.md](../../../../docs/agents/delivery-policy.md)。新 run 保持
原 runtime scope/authorization，另加 scope.delivery_policy={"schema":1,"version":1}。
不允许 integration_branch=default_branch，不允许 merge_default=true。

preflight.py --register FILE --store RUN；FILE 含 task_id、metadata（既有 issue/head/base/source
形状），续轮另含 predecessor。入口实时读默认、生成 metadata.delivery 并调用既有登记。
初票 branch tip 必须等于实时默认；续轮保持原始意图和 starting_point，固定新 head/base，
不覆盖旧 snapshot。旧 run load 不升级；低层 runtime register 不是新安全边界。

dispatch payload.delivery 必须等于任务的持久 delivery。审核另含 subject_task_id 与
subject_delivery，指向持久 subject task，actor 自身仍独立核对。收件保留既有 reports 形状，
最终 root policy 读取被登记 SHA-256 固定的 delivery-verification 回执（详见唯一规范）。
无 snapshot 的精确旧 run/task 可从 accepted legacy 只读投影；未知任务不能借用身份。

## 工作阶段与最终阶段（R5）

register/dispatch 回执带 phase 和 assurance=root_work；真实持久 predecessor 续轮可
pending_sync=true，固定新的本地 head 与实时 default，不覆盖旧 task/origin/starting_point。
collector.local_head 是实际 checkout 头；pr.head_sha/source_head 是实际已发布源，两者不混用。
已观察的旧 PR head 必须对象齐全且是本地祖先，显式和发现 PR 路径采用同样判定。

Root 通过实际 RunStore 在 collector 的 task_context 参数中传递登记，不接受载荷中的
_delivery_context。preflight --plan FILE --store RUN 可做有登记的工作预检；仅 --plan 的
预演不能凭 JSON continuation_of 取得 pending_sync 工作许可。实际 dispatcher 自动
绑定真实 store，仍核 actor/subject 与 action/caller/task 三方一致，发送前重读。

最终只接受 phase=pr、assurance=root_policy、status=pass、匹配 source_head/base_sha 的
结论，并完成既有验证/双审/验收/独立授权。工作许可、routing、bootstrap_required、
restore 或 not_applicable 都不能替代最终证明。正式 blocked 仍非零；不扩大合并权限。
