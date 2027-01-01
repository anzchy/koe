# Koe P1 集成 CI 与安全门禁

## CI speedup owners and required final checks

P1 push runs cover only `master` and `spec/**`. Pull requests still use the default
merged checkout, and manual entry remains available. Both workflows retain
read-only contents permission and do not persist checkout credentials.

`ci_scope.py` runs on every workflow event with full checkout history. It compares
the merge-base to the checked head, reads policy data at both base and head, and
takes the union. NUL paths with rename detection disabled include both deleted and
added paths. Unknown paths select full scope. Comparison, malformed policy or Git
errors select full scope **and fail classification**. A validated policy-code/data
change selects full scope without requiring the old policy file to exist, allowing
the policy bootstrap PR to be checked normally. Manual and initial branch pushes
also run full scope. No policy is executed as code.

Only the six exact ADR Markdown files listed in `ci_scope_rules.json` currently
omit unrelated native lanes. A source-reference search of tools, tests, delegator
scripts, apps and workflows found no native consumer of their contents; the only
test references are pure scope controls. Linux broad discovery, skills checks and
the repository credential scan remain. New ADRs, other docs, fixtures, manifests,
locks, scripts, workflows and tests are full scope by default. Both old and new
policy must agree to narrow a path; policy changes themselves always run full.

| Actual domain | Unique CI acceptance owner |
| --- | --- |
| Python byte contracts and broad Python discovery | P1 `python-contracts` on Linux |
| Kit + Store, CLI tests, binary replay, no-Python-PATH replay | P1 `swift-macos`, `apple_ci.sh macos` |
| iOS shared package and explicit Store compile | P1 `swift-ios`, `apple_ci.sh ios` |
| Real Swift reporting integration fixtures | P1 `swift-macos`, unchanged serial discovery |
| Koe App unit tests (`KoeAppTests`) | P1 `swift-macos`, `apple_ci.sh macos` |
| Package locks of KoeKit, KoeCLI, KoeProbe and KoeApp | `verify_package_locks.py`, in every Apple lane |
| Probe and native Apps (KoeProbe Debug, Koe Release) | Delegator `apple-probe`, CI-only `ci_plan.py` |
| Design values and hard-coded value scan | P1 `python-contracts`, `tests/test_design_tokens.py` |
| Fixed sleeps and unlimited waits in Swift tests | P1 `python-contracts`, `swift_test_waits.py` |
| Linux-skipped NativeLauncherTests and BuilderIntegrationTests | CI wrapper, serial explicit class selection on macOS |
| Swift credential integration fixtures and broad credential gates | Independent P1 `credential-safety` |
| Destructive-command runtime and report guards | Independent P1 `command-safety` |
| Delegator tooling tests | Delegator `inspect`, every event |

The wrapper reuses execution utilities and verifies a fresh Probe xUnit domain. It
never substitutes a cached result. The general local `check.py apple/auto` contract
is unchanged. Dependency compilation or safety prerequisites may build overlapping
code; distinct independent safety evidence is preserved. P1 prepares genuine test
helpers before full Kit/Store/CLI tests. Already integrated PR46 bootstrap code is
called with `--build` and the current private cache locations. Incomplete or unsafe
host source/bootstrap fails. The current integrated shell and full local checker
also prepare C5's `RetentionProcessHarness` once before the real Kit consumer;
declaration/source/link/lock/build failures remain fatal. Probe/App CI-only plans
do not acquire Store helpers. The legacy `ci_plan.py --prepare-test-helpers` entry
does not support retention and is not used by this route; no new fallback or owner
is introduced. No old binary or another worker's implementation is copied.

Root must check these **new required final status names** in addition to the
existing independent safety/context names:

- `P1 final status`
- `Delegator final status`

Their jobs use `always()`. Every selected owned job must finish successfully and
attest its actual checkout HEAD after its commands succeed. A selected skipped,
cancelled, failed, missing or stale-head job fails final status. A failed classifier
also fails final status. Delegator final status additionally requires its always
running skills/inspect job. Unselected native skips are intentional. The two final
checks cover different workflow owners; neither reuses the other's report.
**Repository protection/required-check settings have not been changed.** Root must
configure or explicitly check both final statuses before accepting conditional
native skips for merging; skipped legacy job conclusions alone are insufficient.

## Timing and optional fixture pilot

`apple_ci.sh` emits one `koe-ci-timing` JSON row around each actual resolve, build,
test and replay command. The CI wrapper also records its actual tool invocations.
Rows contain monotonic elapsed time, process exit, checked head, input fingerprint,
numeric tool versions and optional run/attempt IDs. They never include argv, raw
output, exception text or paths. Child output remains in private logs. Each command
exit is propagated; final suite aggregation still fails if any required step fails.
These timings include preparation within the indicated command, not method-level
CPU time. Independent safety job/step costs remain separately available from
Actions timestamps rather than being merged into the shared-domain lane.

Queue and summed runner cost are computed offline from downloaded Actions jobs:

```sh
python -B tools/ci/ci_timing.py actions-cost --jobs jobs.json --created-at 2026-12-28T00:00:00Z
```

Use the actual run creation timestamp. Incomplete/misordered timestamps are rejected.
The output separates group wall time, summed queue, summed execution and macOS/total
runner minutes; parallel job durations are never treated as sequential wall time.
Keep failed/cancelled runs and rerun rate separate from successful-run medians.

CI keeps the original serial Swift reporting fixture entry. The optional pilot is
available for root's scheduled experiment:

```sh
python -B tools/ci/fixture_processes.py --plan-only --workers 2
python -B tools/ci/fixture_processes.py --workers 2
```

The second command genuinely builds fixtures and is for the native executor only.
It runs the original three method IDs/four Swift scenarios with at most two child
processes, each internally serial with fresh fixtures/caches. Missing/duplicate IDs,
zero/skipped tests or failed child exits reject the aggregate. Spawn failures and
interruptions kill isolated worker process groups and reap children, including
native grandchildren. A failed unittest verdict rejects even a spurious zero exit.
Use `wall_seconds` for pairs; per-case `observed_elapsed_seconds` includes result
collection delay and is not an independent child execution clock.
No threads, binary sharing, extra native pool,
artifact fanout or acceptance cache is introduced. Root schedules one heavy request
at a time, including this explicit bounded exception. Keep the serial route unless
comparable target-platform pairs establish a benefit; never enable both routes.

No native timing improvement has yet been established for this candidate. Root
will run native acceptance and paired measurements. Ten later representative PR
groups per comparison stage support broader conclusions; collecting them is an
observation period, not a request to launch artificial production CI batches.

`.github/workflows/koe-p1.yml` 是 JSON 形式的合法 YAML，用标准库解析，无额外 YAML 包依赖。KoeKit 位于 `apps/apple/KoeKit`，独立可执行包 KoeCLI 位于 `apps/apple/KoeCLI`，通过本地依赖引用共享包。CI 只用公开合成契约，不授权设备、凭证文件或个人录音访问。

| job | 必验内容 |
|---|---|
| python-contracts | 私有临时树重建 receive.json，逐字节比较并核对 9/36/8 共 53 例；Python 离线回归 |
| swift-macos | macOS 26、Swift 6 严格并发；先构建 CLI 并独立回放，再构建/测试共享包；保留无 Python PATH 的 CLI 二进制回放；实际运行 Swift Testing 报告门禁夹具 |
| swift-ios | iOS 26 Simulator SDK、arm64-apple-ios26.0-simulator，仅编译共享包 |
| command-safety | Python 真实发送器接入内存 sink，验证可读且禁止删除/清空；独立运行 Swift CommandSafety 并核查实际执行数 |
| credential-safety | Python AST、JSON 结构及 SwiftParser 语法树检查；合成正反例必须能真实失败且日志不含植入值 |

`macos-26` 是 runner 标签，不是可用性保证。手动触发可选择已配置的 `koe-macos-26` 自托管标签和 Xcode Developer 目录。实际 OS、Xcode、Swift、SDK、提交由脚本记录；不符合版本或缺包即非零 `BLOCKED`，不用 mock/Linux 代替 Apple 验收。手动输入只通过环境变量传递；`apple_environment.py` 校验绝对且存在的目录、拒绝控制字符，将 KOE_DEVELOPER_DIR 变为子进程的 DEVELOPER_DIR，并丢弃旧 SDKROOT。两个 Python 安全工具的 xcrun、编译器及测试进程使用同一选择，命令均为参数数组，不做 shell 求值。

## 回放结果与失败隐私

`apple_ci.sh macos` 先构建并运行 KoeCLI 二进制（含无 Python PATH 回放），再运行共享包构建和 swift test。因此回放失败或 swift test 非零时仍能给出公开失败样本，任一步失败都使整项失败。

`replay_summary.py` 只放行当前契约内唯一列表 ID 与完整匹配的现有 CLI 格式：

```text
PASS|FAIL <公开ID> expected=accept|reject observed=accept|reject entries=<受限数字>
PASS|FAIL <公开ID> expected=accept|reject observed=accept|reject reason=<枚举白名单>
Lists: <数字>/9 matched. Download/Ogg vectors: 44 deferred to ticket 04.
```

字段按实际格式组合，不是接受此示意文本。transportFailure、unexpectedFailure 一律为 FAIL，即使 expected/observed 都为 reject；显式 FAIL 不会被改印 PASS。重复、缺失、外国 ID、未知原因、额外字段、路径及原始载荷不输出且导致非零。编译/测试原始日志也不公开或上传。过滤器由 CI 的 Python 3.12 执行，CLI 自身仍须在没有 Python PATH 的隔离环境成功运行。

## 离线命令与验收

从仓库根运行：

```sh
python3 -B tools/ci/check_contracts.py
python3 -B tools/ci/command_guard.py
python3 -B tools/ci/credential_guard.py
python3 -B -m unittest discover -s tests -p 'test_ci*.py' -v
bash tools/ci/apple_ci.sh macos
bash tools/ci/apple_ci.sh ios
python3 -B tools/ci/run_command_safety.py --package apps/apple/KoeKit
python3 -B tools/ci/swift_credential_guard.py
```

开发者原有回放命令不变：

```sh
swift run --package-path apps/apple/KoeCLI KoeCLI contracts/p0/v1/receive.json
swift test --package-path apps/apple/KoeKit
```

Mac job 显式使用 Python 3.12，真实运行 `test_ci_swift_reports.py` 的通过、零匹配、失败及本地依赖夹具；这些只验证报告机制，不代替产品 CommandSafety。过滤零测试、任何跳过、无关套件或报告缺失/损坏均不放行。

**发布验收必备**：在 Mac 的 Python 3.12 虚拟环境运行完整 `python -B -m unittest discover -s tests -v`，包括原 P0 的 `test_pr7_native.py` 和 `test_pr7_builders.py` 两组原生回归。若 CI 环境无法运行这两组，须由发布负责人记录同提交的本机完整回归版本、命令、通过与跳过情况；未补证据即待验收。Linux 的平台跳过（早期为 17 项，数量会随测试增长）绝不能称作全部验收通过。Swift/iOS 验收同样须匹配的实际平台。

本地 `check.py --profile apple/auto` 的完整 Python discovery 在 darwin 且 `swift` 可用时，
会默认真实执行 shared 失败/撤销因果对照，不再需要 `CI_SHARED_FAILURE_NATIVE` opt-in。
旧变量不能覆盖平台或工具条件。Linux/缺Swift仅作平台skip，不能算原生通过，也不放宽
本地零skip收据契约。该因果对照仍只有shared生产者用真实Swift，其metadata/CLI适配
不构成实际26或完整生产端到端证明。

实施者纯验证必须显式选择已知纯/mock类；受支持Mac上不能以“未设置变量”为理由执行
广泛discovery并假设不会编译。完整默认discovery和标准local auto由root统一构建验证。

## 安全检查边界

- 指令检查不是 grep：真实发送方法接内存 sink，先验只读正例，再验删除/清空在写入前被拒绝。合成 AST 变异移除 Python 发送器拦截时，CI 命令必须实际非零失败；运行时输出捕获，不打印植入值。
- 凭证检查覆盖 Python 函数位置/关键字默认值，Swift 字节数组及 Data/Array/[UInt8] 包裹、重复构造、三段及以上常量拼接和参数默认值，以及常见环境值别名日志流。Swift 使用 Xcode 自带 SwiftParser/SwiftSyntax，不新增产品 Swift 包依赖。生产默认凭证被拒绝；测试/支持模块仅允许明确公开的合成值。
- `.env` 若被列入检查名单则直接阻断且不读取。Python/JSON 与本工作流的 JSON 形式均结构化检查；**一般 YAML 不作为 JSON 解析，也不宣称经过凭证字段扫描**，须人工或另配专用 YAML 检查。当前工作流若不再是 JSON 兼容形式仍失败，不静默放宽。
- 静态规则不是完整跨函数证明；反射、动态代码等仍需审核。源码、编译器及失败测试原文不进安全日志，输出只有固定原因、行号及不含文件名的源编号。无 Python PATH 不等于系统绝对路径没有 Python。
- Apple 编排 mock 只验控制流，报告小夹具只验机制；符合平台的真实产品构建测试才是放行证据。固定合成报告夹具为嵌套沙箱禁用 SwiftPM 清单子沙箱，产品 CI 不使用该选项。

## Swift 测试等待检查

`swift_test_waits.py` 扫描 `apps/apple/*/Tests/` 和共用的 `KoeKit/Sources/KoeTestSupport/`，不需要 Swift 工具链，约 1 秒。

| 报告 | 含义 | 怎样修 |
|---|---|---|
| `FIXED_SLEEP` | `Thread.sleep`、`usleep`、`nanosleep`、`sleep(` | 等事件本身，例如由测试打开的闸门或流 |
| `NO_TIME_LIMIT` | 测试可能无限等待，自己和所在套件都没有 `.timeLimit` | 在 `@Suite` 或 `@Test` 上加 `.timeLimit(.minutes(1))`，并让等待在被取消时结束 |
| `SOURCE_NOT_READ` | 括号或引号对不上，文件没有检查 | 修正源码；不能记入基线 |

无限等待指 continuation、`for await`、`await x.next()`、不带时限的 `.wait()` 和 `waitUntilExit()`。

```sh
python3 tools/ci/swift_test_waits.py check    # 检查
python3 tools/ci/swift_test_waits.py update   # 命中减少或改名后，更新基线
```

**基线** `swift_test_waits_baseline.json` 按“文件、套件、报告”记数，只能减少：

- 命中变多：修代码。`update` 会拒绝，不会把它记进去。测试文件或套件改名也算新增，要顺手修好。
- 命中变少：运行 `update`，和代码一起提交。
- CI 还会与 PR 的目标提交比较，手改基线变大也会失败。本机不带 `--base` 时不做这项比较，输出会说明。
- `update --accept-new` 会记入新命中，只用于基线还没进入目标分支，或者规则改严并提高了 `VERSION` 的时候。其他情况下用了，PR 的 CI 仍会失败。

**只写时限还不够。** 时限到了只会取消测试。实测一个不响应取消的闸门：时限 60 秒，进程到 240 秒仍挂着，日志里也没有超时报告。
所以闸门要用 `withTaskCancellationHandler` 在取消时放行，写法见 `apps/apple/KoeKit/Sources/KoeTestSupport/DownloadSimulation.swift`。检查分不出这一点，要靠审核。

**能查到哪一层：** 测试函数、套件的属性和辅助方法、同一测试目标中被引用的类型和函数，一直追到共用的 `KoeTestSupport`。

**时限算给谁：** 按完整的嵌套名称区分套件，`First.Cases` 的时限不算给 `Second.Cases`；文件私有的类型只在本文件内算同一个。扩展跟随它所扩展的类型，外层套件的时限也管里面的套件。扩展前面写模块名（`extension 模块名.类型名`）的认不出，会误报，也可能漏掉写在那里的辅助方法；现在没有这种写法。

**会误报：** 引用了含等待的类型、却没有真正等待的测试；已有自制超时包装的等待。加 `.timeLimit` 即可。

**会漏报：**

- `await task.value`、`settle()`、`while` 空转，以及全局变量和类型别名背后的等待。
- 产品代码里的等待，包括 `KoeAppCore` 的模拟录音卡和内存存储。
- `Task.sleep` 一类挂起式睡眠。多数用于轮询、看门狗或故意挂起，按文字分不开，所以不查；用它判断先后仍是错误，要靠审核。
- 套件里嵌套的辅助类型与全局的等待类型同名时，同一文件中别处引用的那个全局类型。
- 字符串插值里的代码、宏和正则字面量。`experiments/` 不在范围内。

两种写法不算问题：`while true { sleep(60) }` 是子进程在等父进程结束它，后面没有代码，不可能用来判断先后；把工作交给队列、只用 continuation 取回结果的，工作结束它就结束。

这里用文本匹配而不是 Swift 语法树：语法树要在 macOS 上现编译，不能在 Linux 任务里运行，也做不到提交前几秒完成。

## 提交前检查（可选）

检查凭据（Python 和 JSON）、设计值和测试等待，约 1 秒。看的是暂存的内容，不是文件夹里的内容。脚本是 `tools/git-hooks/pre-commit`，单独放一个目录，是因为 `core.hooksPath` 指向整个目录，不能混入别的脚本。

```sh
git config core.hooksPath tools/git-hooks     # 启用，每个克隆做一次
git config --unset core.hooksPath             # 停用
git commit --no-verify                        # 只跳过这一次
```

- 启用后，`.git/hooks/` 里原有的钩子不再运行；同一克隆的所有工作树都会启用。没有这个目录的旧分支不会检查，Git 也不提示。
- 缺少 `python3`，或该提交不含某个检查脚本时，会逐项列出跳过了什么，并允许提交。
- 不运行 Swift 凭据检查和任何测试，每次都会提示。它不代替 CI。
