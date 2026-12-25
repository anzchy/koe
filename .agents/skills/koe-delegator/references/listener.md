# 持久化完成通知

参考 Mado 的 listen-notify.py，以独立进程监控 Herdr，通过 codex queue 投递到明确的 Codex 会话 UUID。仅支持 Codex 收件，不向焦点 pane 键入，不创建第二个 delegator。

## 派发与接管

先通过本机 codex queue --help 核对 --thread/--message/--resume 可用。从当前可信运行环境取得 CODEX_THREAD_ID，并用原生 thread 元数据核对。源 pane、terminal、cwd、branch 来自现场 Herdr 和 Git，不从标题猜测。

每个任务、整改轮和审计轮有唯一 event 和单行 marker。派发前 start，派发后仍确认真实开工。worker 只接受新完成序号或已经观察过 working 的完成；对已完成且已经核对任务归属的在途任务，才传 --adopt-completed。

在项目根目录执行，变量由 delegator 按现场填写。

```sh
python3 -B .agent/skills/koe-delegator/scripts/listen.py start \
  --event "$KOE_EVENT" --task "$KOE_TASK" --thread "$CODEX_THREAD_ID" \
  --session koe --pane "$KOE_SOURCE_PANE" --terminal "$KOE_SOURCE_TERMINAL" \
  --cwd "$KOE_SOURCE_CWD" --branch "$KOE_SOURCE_BRANCH" \
  --marker "$KOE_COMPLETION_MARKER" --run-store "$KOE_RUN"
```

源注册名和标题可变化；terminal、pane、工作目录或分支变化会停止本事件并通知，不能追随新同名 agent。任务简报要求最终 marker 独占一行。不保存终端文本，仅检查精确 marker，消息只包含事件、任务和源 pane。

## 收件

report_ready 是“回执可读取”提示，不能当测试或验收通过。blocked、idle_without_report、source_identity_changed、poll_error、timeout 是需处理事件，禁止自动确认权限。

默认15秒查询，连续5次查询失败通知，成功会重置计数。已空闲但没有报告等待120秒；最长默认600分钟。每轮使用新event，不覆盖旧回执。

投递使用 codex queue --thread <UUID> --message <脱敏元数据> --resume。忙碌会话先排队，空闲时请求继续该会话。电脑和本地服务须保持运行，不承诺休眠期间执行。queued仅代表队列接受，不等于已消费。

本会话收到通知后，先读原始任务、真实回执、工作树与提交，再用runtime.accept_event持久化该事件和非空下一动作，然后确认收件。绑定监听会核验动作定义、归属任务和持久状态；未登记下一动作不能ack。旧未绑定事件只用于迁移兼容。不能根据通知元数据直接关闭票、合并PR或操作设备。

```sh
python3 -B .agent/skills/koe-delegator/scripts/listen.py ack \
  --event "$KOE_EVENT" --thread "$CODEX_THREAD_ID"
```

## 恢复与检查

```sh
python3 -B .agent/skills/koe-delegator/scripts/listen.py status
python3 -B .agent/skills/koe-delegator/scripts/listen.py resume --event "$KOE_EVENT"
python3 -B .agent/skills/koe-delegator/scripts/test_listener.py
```

状态在 Git公共目录/koe-delegator/listeners/<event>/，跨worktree共用、不提交。文件0600、目录0700。config记录源身份/目的会话/期限，runtime记录状态，result记录观测事件，receipt记录queue消息ID，status区分polling、queued、acknowledged、delivery_uncertain。

事件以进程锁去重。发送后但写回执前退出、命令超时或回执不明时，delivery_uncertain停止自动重发。先核对目标会话消息队列，证明未发送后再用新事件恢复。receipt存在即复用，发送中断不得覆盖为starting。PID复用时保守要求检查，不盲目kill。心跳阈值按轮询间隔调整。

每次派发、整改、复审都重新挂监听。恢复先查status，处理失活worker与未消费事件，不重发原业务简报。通知是触发器，任务验收仍由delegator执行。
