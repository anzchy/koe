# Ticket 74 · Wi-Fi 快传，蓝牙备用：验证摘要

## 结论

上一轮（`6b8d903`）的本机离线检查全部通过；审核整改后的数字待填。**从未连接真实录音卡，也从未真实切换网络。**

首轮（`35626cc`）：共享包 753、App 410、命令行 15、Python 690 个测试通过，各平台都能编译。18 项失败对照中 17 项按预期失败，W05 让测试一直等下去，本轮已修。

| 项目 | 结果 |
|---|---|
| 执行源码 | 待填（审核整改后的提交） |
| App 测试 | 待填（上一轮 447 个通过） |
| 共享包、命令行、Python | 待填（上一轮 410 + 356、15、690 个测试通过） |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 待填（上一轮都能编译，Release 中没有演示内容） |
| 凭据检查 | 待填（上一轮通过） |
| 失败对照 | 103 项（含 #73 的 60 项），待填（上一轮 91 项全部按预期失败） |
| 环境 | macOS 27.0.1；目标 macOS 26 CI 尚未运行，以 PR 上的结果为准 |

## 方案

下载沿用 `DownloadModel`，切换沿用 `NetworkSwitchModel`，热点和传输用 KoeKit 的 `HotspotController`、`WiFiDownloadSource`。规则见 `apps/apple/KoeApp/README.md` 的“Wi-Fi 快传”。

KoeKit 有五处小改动：公开取得热点控制的方法；批准时要求热点与核对清单属于同一次授权；“开”之后紧接着“关”不算打开；写入和断开都有时限；热点连接已放弃或断开时，可以立即问到（`CardHotspotConnection.isGone`）。

### “同一条连接”的含义

票面要求热点连接与核对清单时的蓝牙会话是同一条。这里按“同一次授权（会话代次）、同一张重新认证过的卡”实现。
KoeKit 每读一次清单都新建物理连接，一条物理连接只做一件事，所以清单和热点不可能共用同一条。打开热点时会重新认证设备编号；授权结束后，即使重连同一张卡，原来的热点也打不开。

### 时限

| 步骤 | 上限 | 到时怎样处理 |
|---|---|---|
| 写入一条热点命令 | 5 秒 | 按“可能已发送”（`.sendUnconfirmed`）；迟到的结果丢弃 |
| 等录音卡回复关闭 | 每次 10 秒，最多 2 次 | 仍未确认就如实说明 |
| 断开热点的蓝牙连接（`end()`） | 10 秒 | 返回，断开在后台继续；其间读清单会得到“忙” |

`close()` 加上 `end()` 最多约 45 秒。系统蓝牙层的断开另有 5 秒后备时限。这些数值都是估计值。

## 验收对应

除注明外，测试都在 `WiFiTransferTests`。

| 验收 | 测试 |
|---|---|
| 每批切换前确认；核对、批准、打开、下载、关闭、核对、登记 | `listIsCheckedBeforeAndAfterAndNotDuringTheTransfer`、`declinedSwitchChangesNothing` |
| 关闭热点前原件为“待核对” | `originalIsToBeCheckedUntilTheHotspotIsClosed`、`missingOriginalIsFoundByTheLastCheck` |
| 先“可能已连上”，再“已确认是录音卡” | `openPortIsOnlyPossiblyTheCard`、`otherServiceIsNeverCalledTheCard` |
| 每种连接失败各有提示 | `eachFailedCheckHasItsOwnHint` |
| 热点与清单属于同一次授权 | `aHotspotOfAnotherConnectionToTheSameCardIsNotApproved`、`aHotspotEndsWithItsAuthorization`（KoeKit） |
| 连续“开、关”不算打开 | `offRightAfterOnIsNotAnOpenHotspot`（KoeKit）、`hotspotThatTurnsOffAtOnceIsNotUsed` |
| 首次先录入热点密码，再核对；取消时什么都不发生 | `loginIsEnteredBeforeTheListIsChecked`、`cancellingTheLoginChangesNothing`、`anotherTryAlsoAsksForTheLoginFirst` |
| 热点在用户加入之前就关了，立即说明，不再等约 5 分钟 | `hotspotThatEndsBeforeTheMacJoinsIsNotWaitedFor`、`hotspotThatTurnsOffAtOnceIsNotUsed` |
| 写入一直不返回时，关闭和退出仍会结束 | `closingGoesOnWhenAWriteNeverReturns`；KoeKit 的 `openingWriteThatNeverReturnsCountsAsPossiblySent`、`closingWriteThatNeverReturnsIsUnknownAndCanBeAskedAgain`、`cancellingDuringAStuckWriteEndsWithinItsLimit`、`lateWriteResultDoesNotAnswerForTheNextCommand`、`givingUpTheHotspotConnectionEndsWithinItsLimit` |
| 各种没有回应合计 3 次就停；网关晚到不重复检查 | `unansweredChecksEndByThemselves`、`lateGatewayDoesNotRepeatARefusedCheck`（`NetworkSwitchModelTests`） |
| 批准过期单独显示，重新核对后成功，不重启 | `expiredCheckIsNotAnInterruptionAndCanBeRepeated`、`anExpiredApprovalIsReplacedByANewOneWithoutARestart`（KoeKit） |
| 传输中断后用 Wi-Fi 重试同一条；已入库的不重传 | `interruptedRecordingIsRepeatedOverWiFi` |
| 明确确认后才改用蓝牙；已入库的不重传 | `bluetoothNeedsItsOwnConsentAndSendsNothingTwice`、`bluetoothIsNotOfferedWhileTheNetworkIsWatched` |
| 待登记、未发布的文件 | `savedFileIsOnlyRegisteredAgain`、`unpublishedFileStaysToBeCheckedAndIsNeverPublished` |
| 每一步都能取消 | `everyStepCanBeCancelled`（8 步）、`oneRecordingCanBeLeftOut` |
| 退出顺序；强退后两条提示都在 | `quittingStopsTheTransferBeforeTheHotspotAndTheLibrary`、`bothNoticesAreShownAndNothingStartsByItself` |
| 热点未确认关闭、蓝牙中途断开 | `unconfirmedClosingKeepsTheOriginalsToBeChecked`、`lostBluetoothEndsTheTransferAfterTheCurrentRecording` |
| 热点连接不能再用时，退出提示不承诺再请卡关闭 | `quittingPromisesAClosingOnlyWithAConnection`；`quittingWithoutAConnectionPromisesNoClosing`、`quittingDuringATransferWithoutAConnectionPromisesNoClosing`（`NetworkSwitchModelTests`） |
| 核对整批原件时只说实际情况 | `checkWithoutASavedRecordingSaysSo`、`checkOfAllOriginalsSaysOnlyWhatIsSo`（`DownloadTextTests`） |
| 取消时恰好写不下标记，不用再点提示 | `cancellingWhileTheRecordFailsNeedsNoAnswer`（`NetworkSwitchModelTests`） |
| 演示模式覆盖全部状态 | `NetworkDemoTests`、`DownloadDemoTests` |

测试用模拟卡、本机回环上的合成文件服务和隔离文件夹里的真实录音库。每个测试限时 1 分钟。
时限只会取消测试本身，所以测试被取消时还会放开全部等待并结束流程。只有会无限等待的调用需要这样处理，其余等待各有上限。
批准过期的测试不等待真实时间：只让第一次批准的有效期为零，之后的批准用产品的 2 分钟。

## 取舍

- **任何一次失败都结束这次快传。** 先关热点、核对原件，再让用户选择，不停在卡热点上等待。
- **过期要等热点打开后才能发现。** KoeKit 没有更早的检查；发现后不请用户加入，直接关闭。
- **网络恢复检查没有结束时，不能开始蓝牙下载。** 卡的连接要等热点关闭才空出来，用户也可能要处理网络。
- **没有承诺速度。** #8 的测量没有完成，界面只说适合较长或较多的录音。
- **传输中蓝牙断开时，** 正在传的一条可以完成并入库，后面的不再请求。

## 界面静态检查

Faber 只做了静态检查（`STATIC_ONLY_PARTIAL`），运行时未测。与 #73 相比没有新增提示。

## 未验证

- 真实录音卡、真实热点和真实网络切换；热点打开期间蓝牙连接能否一直保持。须单独授权，由 #75 执行。
- 关闭热点后，卡多久能重新接受蓝牙连接并读出清单。
- 本地网络权限的提示、拒绝和允许后重试。
- 2 分钟的核对有效期，对阅读确认页是否够用。
- 1120 × 720、1020 × 560、浅色、深色、键盘和 VoiceOver 的人工查看。
