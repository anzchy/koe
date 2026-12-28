# C2 原验收 AC15 / AC16 精确合成补证

**当前状态：root 独立执行的本机补证通过。** 新测试实际编译通过；新增 **2 个测试方法、4 个参数化 case** 全通过，既有缺失/损坏替代 **1 个测试方法、6 个参数化 case** 全通过。测试源码与阶段断言保持冻结，本次状态更新只修改本文。

任务 `C2-37-AC15-16-TESTS-R1`，固定输入提交 `a6d844bc91404e8b1c944dbe829277cf3dd7280b`；本文执行状态更新为 `C2-37-AC15-16-DOC-R2A`。Issue #37 继续 OPEN。

root 的完整本机 auto profile 通过：Kit **333**（KoeKitTests **220**、KoeStoreTests **113**）、CLI **15**、Probe **180**、Python **272**、skills **250**、合成回放 **9**；真实 PR46Host 构建及相关测试、App build、iOS 共享编译、安全与凭据门禁均通过，0 failure/error/skip。Swift 汇总与 XML 统计的是测试方法，参数化 case 数由对应执行日志另行确认，不能把新增 4 case 写成 4 个方法。

**平台与证据边界：** 实际本机为 **macOS 27.0.1 / Xcode 27.3 / iOS SDK 27.3**。这不是目标 26 环境验证；App build 不代表 App 已启动或完成交互验收，iOS 共享编译不代表 iOS 测试已执行。本轮不涉及设备或用户资料。目标 26、独立双审、提交与后续 PR 仍待核；PR45 合并后的目标 CI 存在独立失败，root 正在诊断，不能以本机通过宣称 Spec35 目标 CI 全绿，也不把旧基线 CI 当作新测试 CI。

**回执与输出修正：** 本文核对了私有相对目录 `.koe-evidence/c2-ac15-16-tests-r1/root-native-r1/` 的 `result.json`，以及 `root-evidence-r2/` 下 full-kit、focused、replacement-controls 三组日志及各自独立新鲜 XML：full Kit 333、新增 2 方法 / 4 case、旧替代 1 方法 / 6 case 均通过。root 第一次定向复跑复用了全量 XML 输出名，原始日志和 JSON 保留；该问题属于证据输出，不据此认定产品问题。root 已在同冻结源码上完成上述三组独立目录补跑。本次未读取受保护的权威私有回执；其权威性、冻结源码一致性及目标 CI 诊断状态采用 root 提供的事实。

**历史实施阶段：NOT_RUN。** 最初实施会话仅静态核对、交付测试，未运行 Swift、依赖解析、CLI、原生 Host、平台测试或 CI；当时的 NOT_RUN 是历史状态，现已由上述 root 本机执行结果补证。本次文档更新会话只核对已有回执，没有重跑构建或测试。错误变体仍未运行，没有 mutation 检出或 RED 证据；正负配对测试通过不等于错误变体被检出。

契约：[C2 AC15 / AC16](../plans/spec-11-p2a/tickets/C2.md)、[同源内容处分表](../plans/spec-11-p2a/spec.md)。实现入口为 `ManagedReusePreservationAcceptanceTests`，两项 `@Test(arguments: [false, true])`，共四个参数化 case。`false` 为同一路径无故障控制，`true` 为定点负例。既有 `DownloadManagedHandoffTests.sameOriginContentReusesOrReplacesMissingCopyWithoutLosingTitleOrHistory` 的缺失/损坏替代与三种登记模式覆盖保持原样，本轮不重复扩展模式矩阵。

## 共用材料与观察

- 使用现有 `C1Fixture`，在临时目录创建全新库和 CRC 有效的合成 Ogg 容器；该容器只用于严格校验，不声称可播放。会话 SN、清单、帧和标题均为合成值。
- 复用现有 `PR46Sessions`、`PR46ListWire`、`PR46Source`、`pr46Report` 与 8 秒 harness deadline；不调用其子进程或证据写盘辅助函数，不改变既有超时。
- 首轮由真实 `DownloadQueue`、`DownloadRegistrationPolicy`、`DownloadFileStore` 和 Store 完成普通登记，确认 `[逻辑录音, 本机副本, 登记操作] = [1,1,1]`，再修改标题并冻结旧登记对象。
- 测试私有 adapter 仅记录真实 `prepareWindow` 返回的 material，然后逐项转发真实 policy，包括资源释放。它不产生 material、处分、receipt、登记结果或文件发布。
- 一份加锁 trace 关联本轮 operation，记录同步边界与 inspection 序号；`queueSettled` 明确观察是否计划自动继续，避免仅靠 finished 事件或等待时长推测队列停止。
- 负例排入第二个项目，断言仍 waiting、无 report、source 仅一个 begin，且显式 `start()` 抛 `busy`。shutdown 后再次读完整 part，防止只证明短暂存在。

## AC15：旧件暂时无法重验

方法：`ac15OldCopyInspectionUnavailablePreservesCompletePart(inject:)`。

真实调用顺序（源码映射；root 本机已执行通过对应正负 case 与阶段断言）：

1. 首轮登记与标题编辑完成时 hook 未启用；旧件仍在原路径且字节完好。
2. 本轮 `intentBefore -> intentAfter`，真实收帧、decoder.finish、严格 part 校验、同步写盘、构造受管 material。
3. adapter 进入 `prepare`，核对 part 字节和 Ogg，记录 `completePartBound`；material 长度和摘要还须与旧件一致。
4. 真实 `DownloadRegistrationPolicy.prepare -> selectDownloadDisposition -> inspectReusableDownloadCopy -> inspectExistingDownloadCopy -> inspect -> verifyContent -> LibraryInspectedFile.validate -> inspection hook`。
5. hook 的第一次回调只在负例抛一次 `temporarilyUnavailable`；当场检查旧件/part 仍为完整字节，未出现 `receiptBefore`，release lock 确实被持有。
6. 原代码 catch 标记 uncertain，拒绝替代；队列报告 pendingReview、停止后续请求，保留完整 part。

阶段区分证据：本轮 material 来自真实接收器且先于故障存在；初次登记已成功，旧件没有被移走或破坏；该 adapter 进入后的首次 Store 文件 inspection 是上述旧件路径。新 part 的首次 Store receipt inspection 在处分选择之后，本负例不应到达 `receiptBefore`。Queue 的 `.prepared` probe 在 policy.prepare 成功后才调用，不能用它给这个故障计时，因此使用测试私有的转发 adapter，无需新增生产 seam。

负例预期：inspection 计数恰为 1、故障计数恰为 1，无 receipt/新发布；policy issue 为 storageUnavailable；pendingReview 且不得继续；本轮无登记操作，计数仍 `[1,1,1]`；旧登记对象、标题、旧件字节不变，完整 part 保留，拟发布目标不存在。

配对正例：同 adapter、同 inspection observer，无抛错；持久 reuse receipt 引用原 recording/copy，计数 `[1,1,2]`，旧件与标题保留，只删除本轮冗余 part，正常完成。

## AC16：凭据后、unlink 前旧件失效

方法：`ac16OriginalInvalidatedAfterReceiptBeforeTemporaryUnlink(inject:)`。

真实调用顺序（源码映射；root 本机已执行通过对应正负 case 与阶段断言）：

1. 完整 material、旧件 inspection、`receiptBefore -> receiptAfter`；receipt 的处分为 reuseVerifiedOriginal，引用原 recording/copy 和本轮 part。
2. 真实复用发布与登记事务完成，观察 `transactionCommitted`；此时库登记事实已提交。
3. `finalizeManaged -> reuseBeforeDiscard` 后先复验旧件和完整 part，进入现有 `beforeTemporaryUnlink` observer。
4. observer **在移动前**断言本轮 receiptAfter、transactionCommitted、reuseBeforeDiscard 均已发生，并确认两份字节完整。负例使用 `moveItem` 将旧件移到同一 fixture sandbox 的保留路径；不销毁旧件。
5. 记录 `oldMovedAside -> unlinkObserverReturned`。返回后真实 `plan.validateOriginal` 再进 inspection，因原名字已失效而失败；尚未进入 `unlinkOwned(part)`。
6. finalize 异常由队列映射为 registered + requiresReview，禁止继续；不把已提交 reuse 登记伪装成回滚。

负例预期：强制顺序 `receiptAfter < transactionCommitted < reuseBeforeDiscard < beforeTemporaryUnlink < oldMovedAside < unlinkObserverReturned < 后续 inspection`；part 完整保留，原路径不存在且保留路径字节完整；无新逻辑录音/副本，计数 `[1,1,2]`（第二条是引用同一旧副本的 reuse 操作）；旧登记对象、标题不变，报告 registered + requiresReview，不得继续。

配对正例：经过同一 observer，保留原件，记录 oldKeptAtUnlinkBoundary；正常 registered 且无需复核、允许继续，part 被清理，原件字节仍在，拟发布目标不存在。此处是当前 live owner 的冗余临时名收尾，不是 C6 扫描或用户清理。

## 执行交接

原实施交接保存在 `.koe-evidence/c2-ac15-16-tests-r1/`，含 handoff、`build_request.json`、冻结输入摘要、逐条阶段预期及当时写集 SHA；其中 NOT_RUN 与旧文档 SHA 均保留其历史含义，不覆盖原回执。root 已使用串行准备的真实 CLI/PR46Host 完成本机定向与全量验证，执行结果及证据输出修正见顶部摘要；目标 26 与后续审核仍待核。本次仅更新本文的私有交接与最新文档 SHA 保存在 `.koe-evidence/c2-ac15-16-doc-r2/`，不创建/修改 Host，也不重新执行构建或测试。

私有错误变体建议仅供 root 在临时副本执行行为鉴别；不改本树生产代码。编译错误、超时、用例未发现或未到指定边界均不得算检出。通过本补证也不自动关闭 #37、变更验收映射、发布或合入默认分支。
