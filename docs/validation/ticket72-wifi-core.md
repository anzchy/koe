# Ticket 72 · Wi-Fi 快传核心：验证摘要

## 结论

离线验收已通过本机测试。执行源码 `447912c7916ef9b534d9d6e0163bcefc16f7c5b1`，已吸收 master `0f4a96d`（含 C4、C6）。此后的提交只增加本文。

- 共享包 641 个、命令行 15 个测试方法全部通过。其中 43 个是新增的，原有方法一个没少。
- iOS 模拟器共享目标、KoeProbe、合同和凭据检查通过。
- 新增套件连续运行 10 轮，全部通过。
- 环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 失败对照

逐个改坏实现后运行对应测试，11 项全部按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 放行删除命令 | `hotspotSenderRefusesEverythingElseBeforeTheLink` |
| 不核对文件大小 | `wrongSizeOrderTruncationAndExtraDataAreRefused` |
| 未确认也报告“热点已关闭” | `unconfirmedCloseIsRetriedOnceThenReportedAsUnknown` 等 4 个 |
| 旧通知可充当应答 | `noticesFromBeforeACommandCannotAnswerIt` |
| 本方停止当成对端正常结束 | `localStopIsNeverThePeersOrderlyEnd` 等 2 个 |
| 静默检查忽略所有错误 | `stoppingDuringTheFinalSilenceIsNotACompletedWindow` |
| 入库策略跳过批准核对 | `anApprovalThatDoesNotHoldRefusesBeforeAnyRecordOrRequest` 等 2 个 |
| 不比较用户所见清单 | `approvalIsIssuedOnlyByASuccessfulCheckAndCoversOnlyItsOwnList` 等 2 个 |
| 允许开热点后才核对 | `aCheckThatDidNotFinishBeforeOpeningIsNoApproval` |
| 批准永不过期 | `approvalExpiresWhenTheHotspotIsOpenedTooLate` 等 2 个 |
| 发请求前不再核对 | `hotspotLostWhileConnectingSendsNoFileRequest` |

## 整批核对

热点打开期间，卡的蓝牙连接由热点控制占用，无法逐个文件重读清单。因此 Wi-Fi 在开热点前完成一次整批核对，之后每个文件只核对已批准的选择、同一张卡和热点状态。蓝牙路径仍逐个文件核对。

从开始核对到开热点默认最多 2 分钟。这个时限没有真卡依据。

## 已知限制

- 卡不提供摘要。大小相同且 Ogg 合法的另一个文件无法识别。
- 热点打开期间卡上清单的变化要等关闭热点后再核对，由 #74 实现。
- 在 TCP 连接阶段取消，最多等到连接时限（默认 10 秒）。

## 未验证

- 真卡行为：热点开关应答、蓝牙断开后热点是否仍开、传输完成后卡是否主动断开。
- CoreBluetooth 热点通道的写入和断开路径，只测了接收部分。
- 切换 Mac 网络不在本票，见 #73 和 #79。
