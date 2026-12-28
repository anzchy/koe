# PR49：C5 基线组合契约（同步 R1）

本轮从 `2f42250b36f59ffb1ecf47af876672c4e4d93407` 开始，root 已准备但尚未提交
`5c75e654669ff78f528200db5ecaeca0aabccc2a` 的合并。公共 C2 基线为
`a6d844bc91404e8b1c944dbe829277cf3dd7280b`。PR49 保持 Draft；本轮是新的同步授权，
不复用旧 Ready、签字或 CI 作为当前组合证明。

实施者不操作 index、ref、提交或 GitHub，不写原 C2 补证会话；原 App、manifest/lock、
workflow、classifier/timing、policy、skills 及受保护 checker 保持 root 合并后的字节。
本轮不提前实现新的失败诊断。

## 两侧契约与实际处理

| 范围 | CI49 必须保留 | C5 必须保留 | 本轮处理 |
| --- | --- | --- | --- |
| 范围与 owner | push/manual 全量、PR 批准分类、两个 final、独立安全 gate | 只有 Kit 消费者准备 Store helper | 保持自动合并实现；实际 plan/run 与 mock 控制复验 |
| PR46 shell 夹具 | `ci_timing.py` 依赖 | `tools/ci` 相对布局、真实 retention 查询及完整导入闭包、查询后精确故障注入 | 选择 C5 setup，并补 CI49 timer 复制项 |
| host 前置 | 唯一直接 PR46Host 准备，真实命令计时、退出与脱敏 | RetentionProcessHarness 准备、声明/源码/链接/锁/构建失败阻断 | 保持两套准备各一次；不启用 CI adapter 备用路线 |
| iOS | 真实 SDK/锁约束与计时 | 显式 `KoeTestSupport` + `KoeStore`，覆盖六共享库，不编译 host main | 自动合并代码不改；静态闭包与实际 shell+mock 调用复验 |
| 诊断 | `python-native-regressions` alias、原私有附件边界 | Swift issue 分类、仅两个封闭空值错误类型 | 自动合并文件逐字不改；两侧方法/断言与限额复验 |

唯一文本冲突在 `tests/test_ci_pr46_host.py`。解决后的文件恰为 incoming C5 文件增加
`ci_timing.py` 复制项，其他字节不变。原18个测试方法 AST 完全一致；真实查询继续运行
复制到隔离目录的 `check.py`、`preflight.py` 及 CI 模块，不使用伪造的“无 retention”返回值。
bootstrap 缺失/链接在查询成功后注入，以便真正命中后续 host guard，而不是用导入失败充数。

## 发现并最小修正的组合缺陷

已完成语法有效的冲突解决后，真实 shell+mock 控制发现：查询后注入的 bootstrap 软链
被首次 CLI 构建的 timer 输入指纹先拒绝。实际 retention 查询返回3，但 shell 退出125，
只报告 `TIMING_OR_COMMAND_FAILED`，没有到达 `PR46_HOST_BOOTSTRAP_REQUIRED`。
这不是原始合并冲突的 SyntaxError，也不算所需 host guard 已检出。

`apple_ci.sh` 因此只做最小顺序修正：在成功 retention 查询之后、首个后续计时命令之前，
若存在 PR46 输入，先用原有封闭原因校验源和 bootstrap；实际唯一准备命令前再复验一次。
未增加第二次构建，也未削弱 timer 的软链保护。相同反例现为查询3、精确 host guard 退出78、
bootstrap 调用0、完整测试0，无泛化 timer 错误。

此修正只处理可复现的同步契约问题，未解释或修复 Spec35 的真实 shared-macos-tests 失败。
普通 push `52301766422` 的根因仍为 **UNKNOWN**。用户给出的同源手动诊断
`52303412845` 在实际26平台全过（Kit356/CLI15/Probe180/Python288/skills257）仅是
先前 root 证据，不能归因于环境、缓存、helper 顺序或 flaky，更不是本轮原生/性能结果。

扩大纯控制后另有一个确定差异：C5 的 retention 构建负例原本要求 shell 聚合退出1，
CI49 的通用 `run_captured` 则把编译器65直接传播出来。未修改这条冻结断言，也未修改通用
计时/退出传播。在 retention 前置的调用点保留 C5 聚合退出1，并立即阻断消费者；其 timing
行继续保留真实子命令65。对应实际反例与重跑日志分别记录，既有环境9项已通过。

## 方法、断言与隐私边界并集

| 文件 | CI49 方法 | C5 方法 | 当前并集 | 当前 assert 调用 |
| --- | ---: | ---: | ---: | ---: |
| `test_ci_pr46_host.py` | 18 | 18 | 18 | 51 |
| `test_apple_check_diagnostics.py` | 40 | 46 | 46 | 186 |
| 受保护 `test_check.py` | 33 | 40 | 40 | 详见私有并集核对 |

PR46 方法逐字 AST 未改；诊断46个方法均匹配一个已接受侧。唯一旧语法差异是 incoming
workflow 测试仍按索引检查旧 full-Apple 命令，而 CI49 已接受的测试按具名 step 检查
CI-only strict wrapper。并集核对明确记录这个既有路由等价，保留原始 AST 差异，未归一化
任何权限、failure 条件、附件路径、限额或安全值。其他诊断/guard 断言没有删除。

自动合并诊断代码保留封闭的 `DownloadTestTimeout()` / `CancellationError()` 分类，未知
或非空负载仍不公开；Python-native alias 继续走原 Python 诊断通道。控制验证原6条记录
上限、所有输入/输出限额、三天私有附件与四文件白名单均不变。该实现和诊断测试文件本轮
不再修改；受保护 `check.py` / `test_check.py` 不直接写入，也无需候选修补。

## 组合验证与被冻结的旧夹具

实施者只运行授权 Python 的明确纯 Python/mock 控制，以及真实 shell/Python 查询配合
假 Swift/platform 工具。私有可重放组合控制验证：两套 helper 各一次且都先于消费者；
PR46 或 retention 任一失败都阻断；iOS 两个显式 target 覆盖当前六个库；同时存在两套
源码时 Probe/App CI-only 实际 plan/run 不查询或构建 Store helper。full local Kit 的配对
路径仍产生两套准备，build 回执不计入 Swift 测试数。

另一个冻结文件 `tests/test_ci_speedup_integration.py` 仍是 CI49 旧 `ci/` 布局，缺少新
retention 查询闭包，其四个方法实际失败，其他较弱故障断言可能因提前查询失败而通过，
不能视作精确 host guard 证明。它不在本轮写集，未直接修改。

私有候选仅调整该文件的 fixture setup：采用 `tools/ci`、复制真实导入闭包、使用授权
Python，并在真实查询后注入 bootstrap 故障。九个方法 AST（含原断言/超时/skip）完全一致，
内存候选九项通过；实际文件仍 **NOT_APPLIED**。root 需要明确接受这个 setup 候选后应用，
再跑实际源码全量检查，不能把内存通过当作已落地。

私有交付目录：`.koe-evidence/ci49-c5-sync-r1/`，含两侧源码、冲突前后、方法/断言并集、
真实反例日志、逐组实际数量、冻结 SHA、候选 base/candidate 哈希和 `build_request.json`。
测试数量以本轮发现与记录为准，不套用历史 Kit356 等数字。

完整 discovery、实际 Swift/GRDB resolve、签名、native host、App、设备、凭据、性能和新组合
目标26 CI 均 **NOT_RUN**。冲突标记已清除不代表 index 已解决：root 仍持有未合并条目和
同步提交；待其固定此同步版本后，再另行授权最小失败诊断，不在本轮混入。

## 最终发现的执行数量

| 选定组 | 方法 | 通过 | 失败方法 | 断言失败事件 | 错误 | 跳过 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 原 PR46 + C5 精确 shell guard | 23 | 23 | 0 | 0 | 0 | 0 |
| 自动合并诊断并集 | 46 | 46 | 0 | 0 | 0 | 0 |
| 环境、锁、受保护 checker 纯控制 | 63 | 63 | 0 | 0 | 0 | 0 |
| CI49 范围、摘要、计时与既有纯控制 | 111 | 111 | 0 | 0 | 0 | 0 |
| 冻结旧 CI49 组合夹具，实际源码 | 9 | 5 | 4 | 7 | 0 | 0 |
| 私有组合重放控制，当前实现 | 6 | 6 | 0 | 0 | 0 | 0 |
| 冻结夹具 setup 候选，仅内存 | 9 | 9 | 0 | 0 | 0 | 0 |

实际仓库选定252个方法中248通过、4个冻结夹具方法失败；私有6个验证方法另计，内存
候选9个通过也另计，不能替代实际源码通过。4个失败方法仍阻塞完整 discovery，root 须
处理所述 setup 候选。没有 expectedFailure、skip 或放宽断言；循环子场景不另算方法。
本表是本轮实际发现/执行数量，与旧 Kit356/CLI15 等真实平台数据口径不同。

## root 已固定同步的后续里程碑

root 随后独立复现旧 speedup fixture 的4个失败方法/7次断言事件，接受仅setup候选，并核对
九个方法 AST 完全不变。在实际源码应用后，root 实际复跑 integration9、host18、C5fixture5、
diagnostics46、environment9、private combination6 和 skills257 通过。上文内存候选记录保留
为当时交付历史，不能混算为这些后续实际源码通过。

正常合并已固定为 `c5041db86a03f667fdb0ee6bc858c199b5971908`，父提交为2f42250与5c75e65，
MERGE_HEAD已结束。root 核对 Apps 与 C5逐字相同，protected checker/test_check 与其自动
合并字节相同。组合真实 Swift／目标26验收仍待 root 后续整体执行。本轮新授权只设计标准
shared失败诊断的 RED；原真实失败根因仍UNKNOWN，不回写或抹去前述原反例。

## shared失败诊断最小 GREEN 当前进展

root已将诊断RED三文件单独固定为 `e386e11f578066eadf1ca04e93f709247c859384`，并实际
完成纯12方法RED和真实Swift失败/撤销因果RED。该真实控制仅shared生产者使用实际Swift，
实际27.0.1/Xcode27.3/Swift6.4.4/SDK27.3，不能视为目标26或完整生产端到端。

本轮授权最小helper与shared失败分支接线后，实施者实际纯12、原60和其他组合保留192
方法均通过，0错误/跳过；所有冻结测试、C5组合实现与受保护源码不变。root仍需在实际
GREEN候选重跑真实因果对照及完整/生产原生/目标26CI，再单独提交GREEN和双审。
本轮未执行上述原生/CI/性能，没有解释原52301766422的UNKNOWN根因或宣称其修复。
