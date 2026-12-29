# C1 GRDB dependency capability probe

这是独立第三方能力样例，不是 KoeStore、产品数据库、C1 公开入口验收或 C2/C5 实现。
仅在新建的、标记过的系统临时目录操作合成 SQLite；不读取现有数据库、凭证、录音或设备。
普通未加密 SQLite；无 SQLCipher、云服务、App 启动或卡请求。

## 候选与锁文件

- 候选：GRDB **7.12.1**，精确 SwiftPM version；release tag **v7.12.1**。
- 来源：<https://github.com/groue/GRDB.swift/releases>。Root 已核官方 Latest 与 tag 提交短摘要 **ba709ef**；本探针作者未联网复核。
- 完整 revision、兼容性、实际 SQLite/SDK/toolchain 尚未验证；`candidate.json` 明确为 candidate_unverified。
- 不提供伪造的 `Package.resolved`。Root 或 runner 首次真实解析后产生该文件，审核其 40 位 revision、版本与来源，再将实际锁文件纳入本探针提交；它没有被 gitignore。
- `verify_pin.py` 要求单一 GRDB remoteSourceControl pin、精确版本、完整 revision 与已知短摘要一致；缺失/错误锁定直接失败。若实际出现额外依赖也失败，交 root 审查，不静默放宽。
- 校验脚本的虚构 revision 只出现在临时元数据测试中，不是可用的依赖锁。
- 探针能力验证阶段允许 runner 在缺锁时执行现有 `run.sh prepare` 真实解析，再校验完整 pin；已有锁必须直接校验，不重写。首次无锁引导不等于正式锁定复现验收。

## 最小 API 和真实行为

库 `C1GRDBProbe` 使用 `DatabaseQueue`、`DatabaseMigrator`、SQL 查询和 GRDB `backup(to:)`。
写入一行合成 ID/摘要，显式关闭；真实读回不匹配即抛错。
备份调用在线一致性备份 API，备份关闭重开后核对；修改源数据后备份仍保留旧值。
迁移 fixture 从建表到增加可空 annotation，再次执行迁移不应破坏原行。
该 fixture 仅证明库迁移能力，不是生产 schema v2，也不做产品 schema 决策。

`C1GRDBProbeCLI roundtrip` 顺序启动独立子进程：seed → read → backup → read-backup → migrate → read。
seed 进程关闭 SQLite 并退出后，另一个进程才读；不是同进程缓存或内存镜像。
CLI 每阶段固定 JSON 成败与退出码；原始 GRDB 错误不打印。子进程失败使父进程失败。
`Process` 仅在 macOS 可执行 target；共享库没有 `Process`。

4 个 Swift Testing 行为测试：真实读回与错误期望负控、在线备份隔离、迁移幂等/保值、缺失数据库拒绝且不创建文件。
6 个 Python 元数据测试覆盖正控、缺失/损坏/错误类型、版本/分支、revision、额外依赖/错误来源。
它们不能替代真实 GRDB 测试，也没有人为要求第三方已有库行为先失败。

## Root 执行顺序

所有命令从仓库根执行。本轮作者只做静态/Python 合成检查，没有执行下面的解析或 Swift 构建。
需要已有 Python 3、Swift 6 与 Xcode；不安装依赖工具、不回答权限提示。

```sh
# 首次：只有在 Package.resolved 不存在时运行，生成真实锁。
PYTHON=python3 bash tools/c1-dependency-probe/scripts/run.sh prepare
python3 -B tools/c1-dependency-probe/scripts/verify_pin.py tools/c1-dependency-probe/Package.resolved
# Root 审核/保留真实锁后，两个独立冷缓存入口：
PYTHON=python3 bash tools/c1-dependency-probe/scripts/run.sh host
PYTHON=python3 bash tools/c1-dependency-probe/scripts/run.sh ios
```

本机可把 PYTHON 指向 root 已核的 Python 3.12 虚拟环境；源码不硬编码私人路径。
每次脚本新建 `.build/runs/run.*` 下的 scratch/cache/config/security，记录 `output.log` 和 pin JSON。
host/ios 先校验锁，再显式预解析到各自空缓存；前后比较完整 pin，再禁自动解析编译，最后再次比较 pin。
不会使用 actions/cache；日志与临时 DB 不上传。

host 实际执行：`swift test`、`swift build --product C1GRDBProbeCLI`，均为 Swift 6、`-strict-concurrency=complete`、`--disable-automatic-resolution`；随后直接运行构建出来的 CLI 的 roundtrip。
库 iOS 编译实际执行：`swift build --target C1GRDBProbe --triple arm64-apple-ios26.0-simulator --sdk <xcrun 取得的 SDK>`，同样严格并发与禁自动解析；不构建/运行 CLI、不启动模拟器或 App。
完整参数在 `scripts/run.sh`；每次采用新 scratch/cache，不能从作者旧缓存推断可复现。

脚本打印实际 OS、Xcode、Swift、macOS/iPhoneSimulator SDK。
本地更高版本 OS/SDK 仅能证明该环境下的 deployment target 26 编译，不能称实际 macOS26/iOS26 SDK 验证。
CI 使用 macos-26，并设置 `REQUIRE_26=1` 同时校验实际 OS26 与 Simulator SDK26；不满足就失败，不改标签求绿。
命令有 `--disable-sandbox` 作为 root 明确执行的 SwiftPM 入口；本轮作者没有尝试运行或规避宿主权限。

CI 仅探针路径或该 workflow 变化，以及 workflow_dispatch；两个 matrix job 独立冷解析。
权限 contents:read，checkout 不保留凭证；无真实设备、产品构建或既有 workflow 修改。

### CI 缺锁引导与真实锁交回

root 可提交本探针和 workflow 后，用路径触发的 push/PR 或 workflow_dispatch 执行；本轮实施者不提交或触发。
每个 macos-26 matrix runner：缺锁才运行 `prepare`；已有锁先 `verify_pin.py`，无效即失败，绝不自动重建。
之后仍执行合成负控及原 host/ios 冷预解析、禁自动解析的真实能力验证，固定版本/revision 检查不变。
本地公开 Git 的 curl18/earlyEOF 是传输失败，不能据此判断 GRDB 不兼容；本流程不修改全局 Git 配置或自动换库。

只有本次 runner 新生成且校验通过的 `Package.resolved` 可上传。构建之后再次验证 pin；即使构建失败也可保留经验证的依赖元数据供诊断。
artifact 固定文件路径为本探针 `Package.resolved`，名称 `c1-grdb-lock-<host|ios>-<github.sha>`，保留 3 天。
没有目录通配，不上传 DB、日志、源码、缓存或用户数据；已有提交锁不会重复作为 runner 生成物上传。
校验失败不上传；上传缺文件或失败会使 job 失败，原构建失败也保持失败，未使用 continue-on-error。
root 分别下载同一 SHA 的 host/ios 锁，在本地用现有校验器验证并核对完整 revision/version 一致；不一致即保留证据并停止正式采用。
生成/取得锁只证明解析得到受检候选，不能代替 API、Swift 测试、进程重开、备份、迁移或 iOS 编译通过。
产品及正式集成仍要求 root 审核并纳入真实锁，再按已审锁在干净缓存解析/禁自动解析构建；不能用该 bootstrap 代替正式锁定验收。
合成临时 DB 保留在脚本新建系统临时根供本地核对，不包含用户资料；只允许清理由执行者明确持有的该新目录。

## 失败与验收状态

遇到 revision 不符、SDK不符、库 API/编译失败或 Swift 严格并发错误，保留本地诊断与实际命令并交 root；不跳过检查、不静默换版/库。
本轮实施者状态为 **BUILD_REQUIRED**：没有执行 Swift tests/CLI/backup/migration/iOS target 或 hosted macOS26。实际锁与运行结果以 root/runner 后续证据为准。
成功能力探针仍不等于产品 C1 的主进程重开、生产迁移/备份、协议入口或后续功能已验收。

## Host roundtrip 受控诊断（C1-PROBE-HOST-FIX-R1）

CI run 52099657710 的已提供软件记录确认：4 个 GRDB 测试、CLI 构建通过，iOS library job 通过；
但 roundtrip 以统一 unexpectedValue 失败，旧输出不能定位子阶段。追加的 root 本地实际复现进一步确认单独 seed 抛 unsafeRoot：
Foundation 将 /private/tmp 的候选根标准化为 /tmp，而原允许表仍包含原始 /private/tmp，命名空间不一致。
本轮已将允许根也统一 resolvingSymlinksInPath + standardizedFileURL；这是依据真实复现的最小修复，**修复后 Swift/CI 尚待运行验证**。
不把它归因为库不兼容，不更换候选/锁，不移除失败路径。

roundtrip 保留 seed → read → backup → read-backup → migrate → read，每次新建 Process 并等待退出后再启动下一次。
父进程现在输出固定 childStarted/childPassed 阶段 JSON，失败输出固定 stage、受控 reason、可用的 childExit 和白名单 childReason。
响应正文、原始 SQL/异常描述、路径、数据库内容均不回显；未知 childReason 只映射 unknown。
仍保留合并 stdout/stderr 的现行为，尚未用忽略 stderr 或替换编排掩盖可能的响应问题。
子进程非零/信号退出、错误 JSON/schema/status/stage、超长输出或明确失败都会使父进程退出1。
主 CLI 用无缓冲文件写入记录诊断，避免阶段证据滞留在 print 缓冲区；这不证明原失败与缓冲有关。

新增 ProbeChildProtocolTests 使用 CLI 实际调用的响应校验器，包含各合法阶段的成功响应正控及上述拒绝负控。
这些纯协议测试不是六阶段真实进程验证；原 4 项 GRDB 断言未改，真实 roundtrip 仍是必须执行的独立门槛。
root 下一次执行原 host 入口或托管 workflow，保留完整阶段序列；首个失败阶段与白名单分类将决定下一轮最小修复。
若新证据仍不足，不自行将失败改成通过，也不能仅凭测试/锁 artifact 宣称采用完成。

追加 ProbeRootBoundaryTests：与 CLI 相同 /private/tmp 拼法的真实建库/关闭/读回正控；允许根本身、同前缀兄弟路径、任意用户根拒绝；根符号链接与 marker 符号链接拒绝。
边界仍按规范化根加 `/` 比较，不接受根本身或字符串前缀兄弟；原 declared/resolved 比较和目录/子项白名单仍保留，另显式拒绝根自身符号链接。
仅规范化固定系统临时根，不把调用者传入目录加入允许表。新增负控只使用隔离合成目录；任意根负控在访问目录前拒绝。
root 的本地复现是在 macOS27，属于诊断证据，不能替代修复后托管 macOS26 / iOS26 SDK 回归。
