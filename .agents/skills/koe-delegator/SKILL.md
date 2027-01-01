---
name: koe-delegator
description: "接管已批准的 Koe Spec 和 GitHub Tasks，按依赖并行派工，持久化收件与下一动作，验证、双审并交付 PR。也用于恢复运行与处理 listener 事件。"
---

# Koe Delegator

Delegator 管调度、集成、真实验证和 GitHub。Implementor 写实现及回归，Opus 与 Agy 独立审查。用户决定产品契约、设备操作范围和最终主干合并。

新票默认遵守[唯一交付策略](../../../docs/agents/delivery-policy.md)：独立短分支、
PR 回实时默认分支、reviewed PR 交付即止。先用 preflight --register 保存 snapshot，
新 run 的 scope.delivery_policy 固定 schema/version；不得改 runtime/advance 授权。
历史精确 #45/#49 只读投影，不回填旧登记。register/dispatch 的 root_work 只允许工作，
真实续轮可带 pending_sync 接手同步/冲突修复；最终必须 phase=pr、assurance=root_policy、
status=pass 且已发布 head/base 与新证据匹配，再过既有双审/验收/独立授权。CI routing
PASS 不能替代最终结论，不得从工作许可推导默认分支合入权限。

## 读取与初始化

1. 读取 AGENTS.md、docs/agents、术语与相关 ADR，以及选中 Spec、票面和最新决定。只处理本次范围。读取[运行契约](references/autonomy.md)，首次生成JSON时读[输入形状](references/inputs.md)，创建或恢复结构化 run；先核对现有 PR、工作树、任务与事件，接管在途工作。
2. 保存当次已有授权、默认与集成分支、任务、验收编号、设备模式和检查入口。复用已有授权。普通实现取舍由代理按 Spec/ADR 自决，契约冲突或缺少必要外部条件时记录具体阻塞。
3. 用[预检与交接](references/operations.md)检查实际工作树、身份、版本、包依赖、共享文件所有者和构建能力。预检失败不发送简报。无权构建的实施者交结构化构建请求给 delegator，不反复尝试同一失败入口。

## 调度与收件

4. 按原生依赖与验收条件选可执行任务。一个写任务一个独立 worktree，写集包含工程配置、清单、资源和测试夹具的所有者。共享契约先可编译，随后才并行消费；有空位即补位，不等待整波。
5. 用 dispatch 注册任务、下一动作和[监听](references/listener.md)，再发送[简报](references/briefs.md)，确认新活动。每次实施、整改和双审使用新事件 ID 和 marker。失败或送达不确定先对账，禁止盲重发。
6. 收事件后核对固定身份、原始报告、实际 HEAD、写集和证据。handoff 中的 PASS 不等于验收通过。先持久化交付和下一动作，再确认事件收件。恢复时处理 pending；对过期外部写动作先读回真实结果，未知则保留 uncertain。
7. 持续执行下一动作，直到交付、用户停止或剩余任务均有具体阻塞。回合结束前确保运行记录与监听有效。listener 负责唤醒；runtime 与持久化动作负责恢复，不依赖临时上下文。

## 验证、双审和交付

8. 使用统一 check 入口在实际候选树验证。记录命令、版本、测试数量与副作用；镜像、零匹配和仅退出0不能替代要求的行为。按[交付门禁](references/delivery.md)核对实际 CI、验收、授权和固定提交。
9. 两位审核者独立审同一 base/head。每位一次只审一项：清空会话，只发一项，等报告写出且审核员停下，再清空发下一项，见[审核派发顺序](references/operations.md)。首轮审全部范围，复审带各自原问题、修复差异及受影响验收，核对回归。代码必改、证据缺口、建议、未授权真机项分别记录。建议不自动成为新产品需求，真实必改必须整改。
10. 证据齐全后只执行已授权的 Spec 合入，读回结果、留证关子票，再重算后继。已合入或已结案时恢复为后续步骤，不重复外部动作。默认主干合并和设备操作不从工单或代理报告推导授权。
11. 指定范围完成后建立最终 PR，组合回归、父票独立验收和双审均通过才 Ready。缺失必验保持 Draft/OPEN 并说明具体范围。最终主干合并按用户当次决定。

## Koe 设备模式

默认离线。真卡操作使用当前授权中明确的设备、停录、样本、操作和有效范围，按模式分别记录只读、选样下载和中断实验。准备不足只挂起依赖它的动作，继续其他独立工作。

下载结果与卡上留存分别记录，默认同卡串行。留存失败或未知时保留完整副本、停止后续传输；禁止删除、清卡、自动对时和上传。CI 只用合成材料。

区分实际 OS、SDK、部署目标和运行/编译结果。沿用当前 Spec 的平台与样本要求，不把 Python 历史、模拟或其他系统的运行结果当作 Swift 真卡证据。

P1 的 #15 关闭需全部基础验收及当次完整清单；父票六条以上真实跨批独立验收。#16 的同源样本和逐条留存、#17 的独立短样本中断仍须真实验收。性能安全停测须保留原因。

## 入口

- 队列与原生依赖使用 scripts/plan.py。
- 持久状态与交付使用 scripts/runtime.py、scripts/handoff.py。
- 预检、派工与统一检查使用 scripts/preflight.py、scripts/dispatch.py、scripts/check.py。
- 固定提交门禁、后继动作与脱敏报告使用 scripts/advance.py、scripts/reports.py。
- 通知与消费使用 scripts/listen.py。运行检查方式见各命令 --help。
- 审核队列与实施派工使用 scripts/agent_session.py，失败对照使用 scripts/red_controls.py。
- 本机完整检查排队使用 scripts/full_check.py，逐票合入默认分支使用 scripts/merge_chain.py（默认只检查）。用法见[调度工具](references/operations.md#调度工具)。

调度思想参考 Mado Delegator，执行不依赖 Mado 的目录或配置。
