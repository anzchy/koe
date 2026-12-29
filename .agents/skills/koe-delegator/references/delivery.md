# 验证、PR 与双审

## 分支与验证

- 新票从已验证仓库实时默认头建独立短分支/worktree，PR 直接回实际默认分支；
  不复用已合并票分支。规划/派工/最终交付按[唯一策略](../../../../docs/agents/delivery-policy.md)
  使用持久 snapshot 和共享 lint。并行票在默认头前进后建新轮次、同步并重验；旧证据不覆盖。
  以下 Spec 汇合条款仅用于 accepted policy 精确 #45/#49 legacy 投影；不得推广成新票默认。
- 等实施者停写。逐文件检查 `git status --short`、跟踪和新文件、范围、敏感信息、构建产物与 `git diff --check`。只按核定路径暂存，复核暂存差异后由 delegator 提交。多工作树同票按确定顺序在干净票分支合并已核对的本地提交。冲突或接口不兼容交负责实施者整改。不得丢弃既有改动、整树暂存、强推或替用户清理工作树。
- 验证最终候选提交本身。只有声明的文件进入验证树。读取本次实际工程、CI 定义和票面，复跑关键成功路径、失败反例、相关回归、跨平台构建和安全检查。记录完整 SHA、OS、工具版本、命令、测试数量、退出状态和未覆盖项。检查过滤测试确有运行，不能用编译成功替代行为验收。
- P1 若已有对应入口，按票运行 `swift test --package-path apps/apple/KoeKit`、KoeCLI 同源回放、iOS Simulator 共享包编译、Python 契约重建对比和 P0 回归。#11 核 9 个列表样本及三套测试替身，#14 补 44 个下载与 Ogg 样本。未获真机授权的工作只可记录离线结果；必验缺失可留 Draft，不标完成。

## 短分支交付

新票 PR target 取持久登记的实时默认名。先允许无 PR 派工，已观察 PR 后核实际 refs/head；
最终使用 delivery_policy.py --store/--task --phase pr；只接受 status=pass、phase=pr、
assurance=root_policy 且 source_head/base_sha 与登记 head/base 匹配的最终结论，再完成
既有 verification、双审、验收和独立授权门禁。规划/派工的 root_work 或 CI routing PASS
不能充当最终证明。真实持久续轮可 pending_sync 开始同步/冲突修复，本地未发布头与
Draft 的已发布 source 分开绑定；旧 snapshot、伪造 predecessor、分叉/未知对象仍阻塞。CI 仅 routing assurance；两者不互换。reviewed PR 后停止，
不得交 advance 自动合入默认分支。bootstrap_required 不算正式政策 PASS。

## 票级 PR（历史 Spec 路由）

在已授权范围推送仅属于本次的集成分支与票分支。先按 head/base 查询已有 PR，复用当前票的正确 PR。验证后用 `gh pr create --draft --base "$INTEGRATION" --head "$TICKET_BRANCH" --title "$TITLE" --body-file "$BODY"`。说明 Spec、Refs、交付、验收证据和剩余风险。避免自动关票关键词。读取实际 PR 与 CI，不能把未触发的 workflow 当作绿灯。

```sh
gh pr view "$PR" --json number,state,isDraft,url,baseRefName,baseRefOid,headRefName,headRefOid,mergeable,reviewDecision,statusCheckRollup
gh pr checks "$PR"
```

需要托管检查时跟进到结束，按项目允许的等价本机路径补证。若只有转为 Ready 才触发检查，核对仓库设置后再做，完成前不得合入。无配置检查须明示。审批、分支保护、未解讨论和待验项分开判断。两位代理的本地审核不能替代 GitHub 强制批准。

## 与提交绑定的双审

基线或 head 漂移时重新验证并重新派双审。用实际 PR 号、完整 base/head、每次唯一的 attempt 标识本轮。先确认 PR 分支、远端提交、本地验证提交和两个审核者可见的提交一致。两人审同一份 `base...head`。首轮覆盖全部范围；复审核对该审查者原问题、修改与受影响验收，并确认全范围影响。新SHA需要匹配的新结论，未改材料可复用已有摘要。

收齐后对照 [回执要求](briefs.md) 核实证据，合并相同问题，保留来源。任一 CHANGES、BLOCKED、不一致或证据不足均暂缓。交给相应 implementor 修复并补回归。分歧以可复现实验和验收标准澄清，需产品取舍时请用户裁决。连续两轮无新证据或同一阻塞反复出现时暂停该项，说明原因与最小决定，不得自动降级通过。

使用runtime保存审查、验证与下一动作，使用reports/handoff核对实际证据，gate.py保留基础一致性校验。把实际回执和验证摘要保存在运行目录。每轮独立一个 JSON 对象，键为 `verification`、`opus-auditor`、`agy-auditor`。每项都要有下列字段。记录真实值，不能把示例当作证据。

| 字段 | 含义 |
| --- | --- |
| pr、base、head、attempt | 数字 PR 号、完整基线 SHA、提交 SHA、轮次字符串 |
| identity | 已核实的执行者身份和会话标识，两位审核者必须独立 |
| verdict、unresolved | 实际结论和待解决问题数组，放行要求 PASS 且空数组 |
| evidence | 可读的脱敏原始报告路径或链接，审核者各自独立 |

从最新 GitHub 回读取得参数，不从旧报告反填。运行记录检查后人工确认来源与内容。

```sh
python3 "$SK/scripts/gate.py" "$RUN/$ATTEMPT.json" "$PR" "$BASE_SHA" "$HEAD_SHA" "$ATTEMPT"
```

此工具只检查记录一致性，无法证明身份、CI 结果、业务验收或用户授权。任何内容、验收要求、PR base/head 变化或重新提交都使旧结论失效。PR 号不同也不得复用。

## 汇合与最终交付

1. 每次汇合前重新核对分支归属、权限、远端 SHA、工作树、双审和检查。若集成基线前进，先把新基线纳入票分支，解决冲突并重新验证和双审。避免强推。仅向已授权的专用集成分支汇合。若已获中间 PR 合并许可，使用 `gh pr ready` 后按仓库策略以 `--match-head-commit` 限定已审提交，禁止绕过保护。读回目标分支实际内容，异常即停。
2. 未获中间合并许可时可在本地独立候选分支验证组合，不能用推送目标分支的方式间接合并或绕过审批。若继续需要远端合并或关闭权限，集中询问一次，其他就绪工作继续。没有授权时保持需关闭的后继票阻塞。
3. 结案按 `docs/agents/issue-tracker.md` 先留脱敏证据评论再关闭，限已授权且完整验收的子票，读回状态、关系与集成结果。禁止只凭 PR 已合并就关闭，尤其不要用模拟替代必验项。网络中断先查已有评论、PR 和分支再重试，避免重复写入。
4. 最终 PR 以真实默认分支为 base、专用集成分支为 head。先检查最新主干变化，进行完整组合回归和父票独立验收，检查差异中无无关任务。创建或复用 Draft，针对整个 PR 独立再跑双审及上述检查。只在全部通过后转为 Ready，最后读回 PR 号、URL、头尾 SHA、检查、合并状态和遗留风险，交给用户。若指定范围尚缺必要验收，明确保持待验状态。不得自行合并到默认分支。
