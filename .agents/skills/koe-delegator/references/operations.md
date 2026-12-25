# 运行与交接

## 唯一运行记录

在仓库根目录取得跨 worktree 共用且不受 Git 跟踪的位置。示例使用数字父票号。无父票时以批准的规格路径和版本生成稳定的短哈希作为目录后缀。

```sh
COMMON=$(git rev-parse --path-format=absolute --git-common-dir)
RUN="$COMMON/koe-delegator/spec-10"
```

预演仅读取。正式运行用 `umask 077`，创建目录。用 `mkdir "$RUN/owner.lock"` 独占写权，在其中记录本次 delegator 的会话标识和时间。已有锁先核对原会话和现有工作，禁止两个调度者并发派单。中断时由同一任务恢复接管，确认旧实例已退出才归档旧锁。暂停或交付后释放自己的锁。

用 `run.md` 保存当前状态，先写同目录临时文件再原子改名。派单、推送、发 PR、审核、整改和结案前先写意图及唯一编号，动作后读回填结果。另存每轮简报和脱敏报告，不提交运行记录。即使未写回成功，恢复时也可按编号核查是否已执行。

| 记录 | 必须能恢复的内容 |
| --- | --- |
| 范围 | Spec、选中票、决策版本、用户授权边界、默认与集成分支、基线 SHA、最终 PR |
| 每票或分工 | 阶段、前置、写集、角色、会话、pane/terminal、工作树、分支、起点与当前 SHA、简报编号、最后进展、下一步 |
| 交付 | PR、实际 base/head、验证命令和证据、各轮双审结论、问题及整改、未验项、集成及工单读回 |
| 暂停 | 具体缺失、可继续的独立任务、需用户处理的最小动作、恢复条件 |

恢复时先比对记录与当前用户指令、GitHub 原生关系、已有 PR、分支祖先、dirty diff、各 pane 的最后报告和活动。发现旧尝试、跑错树、重复角色或未知来源变更，保留现场并只暂停该项。派发过且仍在工作的任务继续监控。手动启动的任务也可接管，在核对已有范围与分工后登记并传 `--active`。无运行中的调度会话时不能承诺后台自动续跑，重新调用同一 Spec 即可恢复。

## GitHub 数据

`scripts/plan.py` 在当前仓库用 `gh` 查询选中票，先取最近 60 条，遗漏逐张补取。脚本只生成候选队列，不会分配代理、写 GitHub 或读取运行记录。`--snapshot` 仅读本地 JSON 数组，不能作为真实派工依据。对已认领或在途的票先核对所有者和活动，禁止重复领取。每次派发前单独读回票面、评论和阻塞状态。遇到关闭后仍在途或验收存疑的票，对原票传 `--active` 或 `--hold`；`closed_pending` 及依赖这些票的任务暂不派发。票单以外的关闭前置也须核对证据，有疑问时对选中的后继票传 `--hold`。

```sh
gh issue view "$N" --repo anzchy/getseed-app --json number,title,body,state,parent,labels,comments,assignees,blockedBy
gh api --paginate "repos/anzchy/getseed-app/issues/$N/dependencies/blocked_by"
gh api --paginate "repos/anzchy/getseed-app/issues/$SPEC/sub_issues"
gh pr list --repo anzchy/getseed-app --state open --json number,title,baseRefName,headRefName,headRefOid,url
```

依赖数据截断时分页核全后手工排程。网络失败或权限问题时保留最后状态，重试只读查询，不把空响应当作无依赖。缺少原生关系时按 `docs/agents/issue-tracker.md` 的父票清单及子票文本回退，核对双边、状态、范围、闭环和外部阻塞。正文中比图更严格的门槛仍生效。计划和原生关系有矛盾时，仅挂起受影响项，列清冲突。不要擅改依赖、标签、他人指派或扩大票单。

## 识别 Herdr 与派发

按本机 `herdr --skill` 检查运行环境与 CLI。若当前无权操作该 session，先完成只读排程，报告具体阻塞。始终限定 `koe`，不得向当前焦点盲发。

```sh
herdr --session koe agent list
herdr --session koe workspace list
herdr --session koe tab list --workspace "$WS"
herdr --session koe pane get "$PANE"
herdr --session koe agent read "$PANE" --lines 20
```

- 联合核实注册名、tab 标签、角色、实际 agent 类型和模型、工作目录、pane_id 与 terminal_id。标签 `gpt-imple-2` 可能仍注册为 `gpt-imple-p1`。同一终端只算一个人。另一同名标签、模型不符或身份不明时先消歧。不要把旧 pane ID 当固定配置。
- 一个实施者同时一个任务。每个写入任务有独立分支和独立工作树。优先接管准确匹配的已有工作。新任务由 delegator 从已验收的集成 SHA 创建，例如 `git worktree add -b "$BRANCH" "$WT" "$BASE_SHA"`。选未占用路径，核对 Git 主目录一致、branch、HEAD、写权限。不要让处于其他树的代理越界写入。若需新会话，在用户授权拓扑下将对应角色启动在目标目录，核验运行身份后再派。审计仅使用固定提交的只读视图，独立上下文。
- 忙碌、身份不符或正在等待用户的 pane 不得覆盖。既有会话不可用时可使用用户已认可的同角色同模型入口，验证实际身份。不得假冒指定角色、用同一人给两份签字或未经授权修改模型、权限、配置。无法补齐时标注缺席。
- 按简报模板生成短文本，派发前再核对目标 terminal_id。给独立任务同时发出，避免阻塞在第一个等待上。

```sh
herdr --session koe agent prompt "$PANE" "$BRIEF"
herdr --session koe agent get "$PANE"
herdr --session koe agent wait "$PANE" --timeout 120000
herdr --session koe agent read "$PANE" --source recent-unwrapped --lines 30
```

每次派发都核对新一轮活动和简报编号，在独立等待中处理先完成者。超时先看状态、输出及工作树进展，有进展继续等待。若没有活动，先辨认卡在确认、环境失败、未送达或进程退出。只有确证未送达才重发。禁止代答权限弹窗、强制清屏、重启忙碌会话或接管别人的终端。停滞无法安全推进时保留现场并报告。


## 完成事件自动回传

每次派发使用[持久化完成通知](listener.md)。默认采用独立进程加明确Codex thread队列，不依赖本回合阻塞等待。实施与审核使用不同的event ID；blocked或无报告空闲也通知，不能只监控成功。收到后重新核对当前报告和Git状态再ack。手工agent wait/read保留为故障核查手段。回合结束后监听仍可运行，电脑或服务停止则须恢复；通知queued与实际acknowledged分开记录。
