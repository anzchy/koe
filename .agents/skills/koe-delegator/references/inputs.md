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

register输入task_id及metadata。metadata含issue/attempt/base/head/source/status，后续门禁需pr/required_ci/required_checks/required_criteria/reports。source含session/pane/terminal/cwd/branch。生命周期使用status，不另写phase。

固定身份及版本不可变，新提交使用新轮次task_id。受控update_task可补PR/报告/检查配置，使用expected_revision防覆盖；在途dispatch配置不能改。

required_ci是实际CI名称的非空列表，同名全部必选记录都须成功；非必选条件作业可SKIPPED，但不算通过证据。required_checks为独立检查ID，required_criteria把验收ID映射为automatic/manual_observation/device。reports记录相对source.cwd中.koe-evidence的path和文件sha256。

## 派工

dispatch.py --payload FILE --store RUN --owner UNIQUE_ID。每次执行实例用新owner。

必填task_id/action_id/event_id/thread/marker/brief_file/pane/terminal/cwd/branch/head/write_set。thread是delegator UUID，head是actor工作树真实HEAD，marker单行唯一。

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
