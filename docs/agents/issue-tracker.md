# GitHub Issues

在仓库内使用 `gh`。每次会话首次创建工单前，用 `gh repo view --json nameWithOwner`
确认目标为 `anzchy/getseed-app`。若不一致，先向用户确认。

## 工单操作

- 发布规格或工单用 `gh issue create --title "标题" --body-file -`，从标准输入传入正文。
- 读取用 `gh issue view <n> --json number,title,body,labels,comments`。
- 列表用 `gh issue list --state open`，按需加 `--label`。
- 创建子票用 `--parent <parent>`，已有票用 `gh issue edit <parent> --add-sub-issue <child>`。
- 设置依赖用 `gh issue edit <child> --add-blocked-by <blocker>`。
- 查询未关闭的阻塞项数量用 `gh api repos/{owner}/{repo}/issues/<n> --jq .issue_dependencies_summary.blocked_by`。
- 原生关系不可用时，在父票列任务清单，子票注明 `Part of #<parent>` 和 `Blocked by: #<n>`。
- 用 `gh issue edit` 的 `--add-label` 或 `--remove-label` 更新标签。
- 先用 `gh issue comment` 记录结论，再用 `gh issue close` 关闭。

## Pull requests

**PRs as a request surface: no.**

## Wayfinding operations

- 地图使用 `wayfinder:map`，决策子票按类型使用 `wayfinder:research`、
  `wayfinder:prototype`、`wayfinder:grilling` 或 `wayfinder:task`。
  地图与决策票只用 Wayfinder 标签。先建子票，再关联依赖。
- 用 `gh api --paginate repos/{owner}/{repo}/issues/<map>/sub_issues` 读取子票。
  按地图顺序选择第一张未关闭、无人认领且所有阻塞项都已关闭的子票。
  无原生关系时按父票清单和子票依赖判断。
- 开工前用 `gh issue edit <n> --add-assignee @me` 认领。
  结案时评论答案、关闭子票，再在地图的 `Decisions so far` 下添加带链接的标题和一句摘要。
