# 标准 CI shared 失败的有限诊断：RED 规格

本轮起点 `c5041db86a03f667fdb0ee6bc858c199b5971908`。只新增回归与本文，并在同步文档
追加 root 已完成的里程碑；不修改生产 shell、诊断器、解析器、workflow 或旧断言。
原 `52301766422` 的真实失败根因仍为 **UNKNOWN**，本轮补的是观测能力，不是修复该故障、
缓存、环境或所谓 flaky。没有 Ready、发布或合并授权。

## 缺陷与最小 GREEN 边界

标准 `apple_ci.sh` 将每次命令原文写进同一个 scratch `command.log`。shared 测试非零后
仍执行 CLI 测试，后者覆盖旧日志；EXIT trap 删除 scratch。现有有限诊断器有 `--summary`
接口，但标准 shell 没在覆盖前调用，因此成功保留产品非零并不意味着失败原因可核验。

GREEN 只需在 shared 失败分支、CLI 调用之前做一次最小快照和既有诊断调用：

1. 用本次实际 `git rev-parse HEAD` 的既有值绑定 `environment.head`；检查名使用现有
   `koekit-tests`，不能借其他作业或旧报告。
2. 在 repository 的 `.koe-evidence` 下安全新建每次独有的0700目录。父链拒绝链接或越界，
   summary/log 使用0600、独占创建、单链接普通文件，不覆盖既有用户文件。
3. 在 CLI 改写原日志之前复制本次原文；新快照有界。超过现有限额不得输出部分断言值或
   误称方法已执行，可使现有消费者报告 `LOG_TOO_LARGE` 或明确 truncated/unknown。
4. 以既有 `apple_check_diagnostics.py --summary ...` 消费快照，只公开它当前白名单 JSON。
   不加生产解析器、workflow/job、runner、编排或上传附件，不放宽 descriptor-relative 读、
   日志/记录限额、符号和路径白名单。
5. 产品失败仍聚合为原来的非零；诊断失败不能替换成成功，不能阻断原有 CLI 检查。成功
   shared 不产生失败诊断，也不复用旧失败快照。timing 字段、实际子退出和原 timeout 不改。

## 回归结构与真实组件

`tests/test_ci_shared_failure_summary.py` 的纯组有12个方法：10个标准入口控制，2个既有
消费者对照。真实 Bash、生产 shell、计时器、retention 查询与 Python 诊断器执行；只有
Swift/platform/非目标 CLI 工具是明确合成适配器。

独立临时 package 不声明 Store/C5。retention 查询运行真实源码和实际导入闭包，合法返回3，
不是 mock“无 C5”。复制当前 CI Python 闭包，避免把缺失复制模块当行为 RED。实际诊断器
源码逐字复制并校验哈希；薄观察器只记录输入和调用时序、注入负例，然后调用未修改的
真实 `main()`，不伪造其 JSON。原有诊断限额与解析器没有任何改变。

标准入口功能回归不自建替代产品报告：要求未来生产者实际创建本轮私有 summary/log，
检查真实消费者在 CLI 前读取该失败，且快照在原 scratch 清理后仍可读取。两个消费者
对照则明确独立：从实际 `command.log` 在 CLI 覆盖前观察到的生产者字节构造控制输入，
调用真实消费者，证明消费者本身可定位并拒绝不安全输入；它们不是标准入口已接线证明。

配对覆盖：

- shared 确定性失败后 CLI 成功，仍有当前 HEAD 的有限 `koekit-tests` 诊断；timing 仍为
  实际失败7与 CLI成功0，shell仍非零；同入口成功不生成虚假失败。
- 实际消费者被导向不存在的控制输入而失败，产品仍非零且 CLI 继续。
- helper 未准备成功不能冒充 shared 方法失败；编译/import 错误或仅有 run 汇总不带
  已执行方法 ID。合成 Swift 文本不是实际 Swift 方法执行证明。
- 敏感标记、未知方法/路径、生产者输入再被改成 log 软链、越界 evidence 或坏 head，
  均不得泄漏或错归因。
- `.koe-evidence` 已是用户文件/链接时不覆写、不跟随；重复失败必须新建不同私有目录，
  保留之前快照及用户哨兵。超限输入保持有界且不归到具体方法。

当前 RED 会在“未输出诊断／未调用消费者”处失败；后续 fresh-directory/mode/limit 等
断言尚不能算已验证生产写入器通过。无故障、helper故障和不安全父节点的无泄漏通过，
也不能替代缺失 hook 的失败回归。

## root-only 真实 Swift 因果对照

单独的 `NativeSharedFailureIntegrationTests` 有1个 opt-in 方法；实施者纯组不选择它，
本轮真实 Swift **NOT_RUN**。root 运行入口：

```sh
CI_SHARED_FAILURE_NATIVE=1 PYTHONPATH=tests python -B -m unittest test_ci_shared_failure_summary.NativeSharedFailureIntegrationTests -v
```

root 使用其授权的实际 Python/工具链并串行调度，不与其他共享 Mac 重任务并跑。
不设 opt-in 而广泛 discovery 会将此新增 native 方法标为跳过；那不是通过，必须单独补证。

对照创建无外部依赖的临时 Swift package，测试 target `SharedFailureTests` 的真实方法
`SharedFailureProbe.standardSharedFailure()` 内写确定性的 `#expect(false, synthetic marker)`。
标准 shell 的 shared build/test 参数转交实际 `xcrun --find swift`；native适配器不改 stdout、
stderr、进程退出或实际新鲜 xUnit。必须看到真实方法 started、唯一匹配 testcase、failure
节点且无 skipped，才能确认编译、发现并进入方法。import/setup 错误、零匹配、超时或自造
Swift 文本均不满足见证。

随后在同一 package 只撤销 false→true，再走同一标准入口，必须真实 testcase passed、
进程退出0且不产生失败诊断。两次真实阶段都执行后，才断言失败阶段已在 CLI 覆盖前诊断，
所以旧 checkpoint 的 native RED 也能完成撤销错误的正例，而不是提前中止只跑负例。
safe pair 事实保存在该 TestCase 的 `last_pair_evidence` 类属性，root 可另行保存到私有证据。

适配边界必须随结果报告：platform版本检查、CLI build/replay/test是非目标合成适配器；
实际 shared Swift 使用真实 SDK/Developer/PATH，显式禁用临时 manifest sandbox，保持其他
标准 shared 参数与新鲜报告目录。实际 OS/Xcode/Swift/SDK/source HEAD 另行记录。
这证明 shared生产者→标准shell→既有消费者的局部因果链，不是生产端到端或macOS26验收。
任一真实编译/发现前提失败须报具体阻塞，不能算确定性方法失败已捕获。

## 证据与未执行边界

私有目录：`.koe-evidence/ci49-failure-summary-red-r1/`。内含纯组真实 RED/保留控制日志、
逐方法数量、冻结输入/SHA、native `build_request.json` 与最小 GREEN 建议。
所有 native、GRDB resolve、签名、App/设备、性能和实际 CI 均 **NOT_RUN**。
实施者没有真实 Swift/clang/codesign 调用。root 独立复现并提交 RED 后，才能授权 GREEN。

最终纯组实际结果：12个方法中5通过、7失败，10次断言失败事件，0错误/0跳过，suite exit=1；
5个成功、5个失败 subtest 属于这些方法，不能另计。7个失败方法均卡在标准入口未输出
诊断或未调用实际消费者，不是 setup/import/编译环境错误。两个实际消费者对照已通过，
因此不能把“标准入口未接线”误写成消费者已失效。

另选既有 diagnostics46、workflow6、timing8 共60个纯/mock方法全部通过，0错误/跳过。
新增 native 类的1个方法明确未选择、未执行，故本纯组不是把native skip算零跳过的全量
discovery。其真实失败/撤销正例、写入器的后续私有目录与快照断言，仍需root在对应阶段执行。

## 最小 GREEN 实现与实际纯组验证

本轮起点为 `e386e11f578066eadf1ca04e93f709247c859384`。上述 RED 保留为历史；13个新增
方法及全部旧断言、timeout、生产诊断器和限额逐字冻结，没有修改测试来获得通过。

**root提供的真实RED来源，不是本轮实施者执行：** 纯12方法有7个失败方法/10次断言失败，
0错误/跳过。真实Swift类1方法已经实际完成两阶段：唯一失败方法的编译、发现、started和
failure testcase见证成立；只改false→true后，同入口唯一方法通过；shell分别1/0且CLI继续。
唯一RED是诊断frame为0。实际macOS27.0.1 / Xcode27.3 / Swift6.4.4 / SDK27.3；仅shared
build/test真实，metadata/CLI适配仍合成。它不是实际26/完整生产端到端，亦不解释52301766422。

本轮实现仅在标准shared进程非零分支调用 `shared_failure_summary.py`。先保存
`run_captured` 的实际失败状态并设置原聚合失败，再于CLI覆盖日志前执行helper；后续CLI和
原非零聚合保持。成功路径及Store域校验路径不新增失败诊断。两套helper、C5聚合退出、
iOS目标、owner和timing函数不改。

新增helper仅做本地快照传输：

- descriptor-relative逐级 `O_NOFOLLOW` 打开repo/证据/源目录；父项为文件或链接、越界、
  非属主或不安全可写目录时固定失败，不chmod既有用户文件。
- 每次独占新建 `.koe-evidence/shared-failure-<uuid>/`（0700），summary/log使用
  `O_EXCL|O_NOFOLLOW`（0600、普通文件、单链接），不复用或覆盖旧证据。
- 源是本轮私有scratch的command.log；最多读取既有1MiB上限+1哨兵字节，核对读前后状态，
  保留真实输入不新增Swift解析。caller只为新建scratch取物理路径，避免macOS系统TMPDIR
  别名被当作可疑父链接；证据树及任意源链接仍按descriptor规则拒绝。
- schema1绑定本轮checkout SHA与现有koekit-tests、swift kind和捕获的检查退出码，不编造
  实际方法/域/测试数量。消费者仍对符号/路径/记录分类作唯一裁决；超限为其LOG_TOO_LARGE。
- 只调用未改的消费者 `--summary`，捕获stderr和异常，公开既有有界JSON envelope；
  available结果必须匹配本轮HEAD。消费者unavailable保留安全状态，异常/缺失组件仅输出
  固定 `SHARED_FAILURE_DIAGNOSTICS_UNAVAILABLE`，绝不cat/tee原文或路径。

没有新parser、runner、编排、第三方依赖、workflow/job、附件或权限服务；私有附件白名单与
限额不变。diagnostic的非零不覆盖产品失败，也不取消CLI；helper自身未能启动时shell同样
仅给固定安全unavailable状态。原native/平台门禁没有放宽。

本轮实施者实际执行的纯组为12方法全部通过（10个成功subtest），所有后置的安全目录、
快照存活、新叶唯一性、哨兵/外部目录不变、消费者失败、链接/越界/坏HEAD与超限路径
已实际触达。既有diagnostics/workflow/timing60方法及其他fixture/组合/checker保留192方法
也全部通过；总计264方法，0失败/错误/跳过。新增native类明确未选、未开启opt-in。

额外17个直接fixture探针单独记录，不另算unittest方法。它们包含缺helper、helper启动崩溃、
缺消费者和消费者崩溃；均只给固定unavailable、shell1、CLI继续、原timing7/0。具体reason
及退出映射见私有 `negative-control-map.json`。

真实Swift/native/签名、完整discovery、生产原生、新头目标26CI与性能本轮均 **NOT_RUN**。
root应在实际GREEN候选复跑同一真实失败/撤销因果对照，再做完整验收和双审；PR49仍Draft。
本轮补齐观测能力，不把原UNKNOWN产品失败说成已修复或flaky，也不声称提速收益。

## Opus R3 CI49R3-F1：默认 native 门禁 RED

本轮起点 `2e92476a533292e2dca3d311f271e7570d7c0541`，仅新增
`tests/test_ci_native_default_gate.py` 并追加本节。生产实现、旧测试及13个诊断方法均冻结，
没有提前移除环境 guard、修改workflow/ci_plan或放宽本地checker零skip契约。

root提供的默认反例本轮也实际复现：清除 `CI_SHARED_FAILURE_NATIVE`，仅运行原
NativeSharedFailureIntegrationTests，得到1方法、1skip、0failure/error、unittest退出0；
实际 `check.checked_count('python', 原始日志)` 为False，counts为executed0/skipped1。
fixture调用0，没有执行Swift。完整local apple/auto的Python discovery包含该类，因而默认
受支持Mac也会被这项新skip使整份收据失败。先前启用变量的395结果不覆盖此默认路径。

新增纯gating组有8个方法：5通过、3个断言失败、0错误、0framework skip，suite exit=1。
失败是支持Mac/可用Swift但未设变量仍skip，以及显式变量在Linux触发平台断言、缺Swift
时仍尝试fixture。SkipTest被显式捕获并转为观察结果，默认缺陷因此是断言RED，未将
framework skip或真实工具环境错误冒充RED。

支持条件在fresh import前mock，兼容未来decorator-time或runtime判断；fixture-entry
sentinel在任何实际工具查询/编译之前阻断。unsupported平台/工具、向后兼容变量及原
checker对真实unittest skip日志的拒绝、对纯Python零skip控制的接受均有配对。
这些只是纯条件/原谓词控制，不是平台伪造出的原生验收PASS。另14个既有纯/mock控制通过，
0错误/skip。默认反例的1个真实framework skip单独计，不混入新RED组的0skip。

最小GREEN另待root授权：去掉native方法必须设置环境变量的条件，按
`test_ci_swift_reports.py`的darwin+可用Swift工具链条件支持Mac默认真执行，unsupported
正常skip，显式变量不能制造实际支持。保留原两阶段Swift因果方法及全部后续断言；
`check.py`零skip规则不得放宽。root下一阶段需要不设变量跑真正Swift因果对照及标准
默认full/checker。本轮真实Swift/native、完整默认full/CI与性能均 **NOT_RUN**。
不套用旧395/257或未核的新头CI作为本轮结果；PR49仍Draft，无Spec/master或PR51权限。

## CI49R3-F1：默认条件最小 GREEN

本轮从独立RED提交 `b0a7ad256fbab8e31e29bc4c51f8a32ea4357b4c` 开始。前文opt-in执行
说明及其结果保留为历史，不是当前受支持Mac的默认契约；过去395使用了变量，不能改写成
默认验收，也不能反驳已复现的零skip兼容回归。

唯一测试修复是stdlib `shutil` import、class级darwin+`shutil.which('swift')`条件及相关注释，
删除方法开头的环境变量skip块。条件与现有Swift reporting fixture一致。支持Mac默认会
真实进入原native因果fixture；Linux或缺Swift正常平台skip。旧变量已不参与选择，设1也
不能绕过unsupported条件。没有新runner、workflow、owner或备用路线。

原13方法中，另外12个测试方法及全部fixture函数AST不变；native保留last_pair重置、
平台assert和完整两阶段体。将旧方法只去掉原环境guard后，其AST与新方法完全相等，
21个核心assert调用保持相同。冻结的8个gating方法、checker零skip规则及全部生产脚本、
限额/白名单、Apps/locks/skills均未修改。不能宣称全部13个方法AST完全不变。

实施者只显式运行纯/mock类，不运行默认广泛discovery suite。新的8个纯gating方法已通过，
模拟平台/工具只用于fixture-entry sentinel条件验证，不算实际支持平台/原生验收。
独立只做discovery的计数实际为403（loader无错误，执行0），不是把395+8当执行结果；
确实仍发现原native类，而非移至默认不发现的位置。

Root仍需清除 `CI_SHARED_FAILURE_NATIVE`，在实际受支持Mac运行原native类、完整默认403及
标准local auto，记录真正编译/发现/started/xUnit/退出/privacy/timing/CLI/frame见证和零skip
收据。本轮上述native、真实Swift/clang/codesign、默认full/checker、目标26CI与性能均
**NOT_RUN**。原SDK/metadata/CLI适配范围不变，局部因果对照仍不是实际26或生产端到端。
PR49仍Draft；需Root独立GREEN提交、新头复审/CI后再评估Ready，无Spec/master、关票或
PR51发布权限。本轮仅处理CI49R3-F1，没有追加可选加固。

本轮精确纯组结果：gating8、原诊断纯12/消费者控制、diagnostics/workflow/timing60及其余
fixture/组合/checker纯192，共272个方法全部通过，0failure/error/skip。gating中的fixture
入口仍由sentinel阻断，不是native PASS。另以子进程tripwire保护的discovery实际收集403个
方法，loader错误0，执行0，native执行0。原13方法/新8及整个模块（仅gate/import例外）的
AST和字节证明、精确diff、命令及Root无变量构建请求见
`.koe-evidence/ci49-r3-native-gate-green/`。本轮未执行完整默认403或local auto。
