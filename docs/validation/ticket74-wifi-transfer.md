# Ticket 74 · Wi-Fi 快传，蓝牙备用：验证摘要

## 结论

`597833c` 通过了全部本机离线检查；之后的 `dca529a` 只改了一段注释，重跑了共享包和 App 测试。**从未连接真实录音卡，也从未真实切换网络。**

首轮（`35626cc`）：共享包 753、App 410、命令行 15、Python 690 个测试通过，各平台都能编译。18 项失败对照中 17 项按预期失败，W05 让测试一直等下去，本轮已修。

| 项目 | 结果 |
|---|---|
| 执行源码 | `597833c`（限时收尾整改并修复 macOS 26 上的崩溃之后）；`dca529a` 只改注释 |
| App 测试 | 459 个通过 |
| 共享包、命令行、KoeProbe、Python | 773（410 + 363）、15、204、690 个通过；delegator 脚本 264 个通过 |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 都能编译；Koe Release 里没有演示内容 |
| 凭据检查 | 没有发现问题 |
| 失败对照 | 120 项（原有 103 项，限时收尾新增 17 项），全部按预期失败 |
| 环境 | 本机 macOS 27；目标 macOS 26（Swift 6.3.3）的结果见下一节，最终提交的 CI 结果写在 PR 里 |

## macOS 26 上的崩溃

`92f16dc` 在本机全部通过，但目标 CI（macOS 26、Swift 6.3.3）的共享测试中途退出：`freed pointer was not the last allocation`，位置是 `LimitedClosingRadio` 里的等待，很可能是在它被取消时。这是产品代码，不是测试的问题。

- 修复：真实的等待改用其他时限已经在用的 `ContinuousCardDeadlineClock`，不再写成默认参数里的闭包。
- 确认：同样的修复在 CI 上把共享测试完整跑了四遍，都没有再退出；其中正式检查那一遍全部通过（共享包 773、命令行 15、App 459）。另外三遍是诊断用的，没有走正式检查的准备步骤，每遍都报告 74 处失败，很可能是缺少事先编译的辅助程序；没有逐条核对。
- 原因没有查清：六个小程序试了这种写法和几种相近的写法，在 CI 上都没有重现。本机（Swift 6.4）从未出现，所以只靠本机检查发现不了。

## 方案

下载沿用 `DownloadModel`，切换沿用 `NetworkSwitchModel`，热点和传输用 KoeKit 的 `HotspotController`、`WiFiDownloadSource`。规则见 `apps/apple/KoeApp/README.md` 的“Wi-Fi 快传”。

KoeKit 有六处改动：公开取得热点控制的方法；批准时要求热点与核对清单属于同一次授权；“开”之后紧接着“关”不算打开；写入和断开都有时限；热点连接已放弃或断开时，可以立即问到（`CardHotspotConnection.isGone`）；
蓝牙连接迟迟关不掉时，所有等它关闭的步骤都有时限（`LimitedClosingRadio`）。

### “同一条连接”的含义

票面要求热点连接与核对清单时的蓝牙会话是同一条。这里按“同一次授权（会话代次）、同一张重新认证过的卡”实现。
KoeKit 每读一次清单都新建物理连接，一条物理连接只做一件事，所以清单和热点不可能共用同一条。打开热点时会重新认证设备编号；授权结束后，即使重连同一张卡，原来的热点也打不开。

### 时限

| 步骤 | 上限 | 到时怎样处理 |
|---|---|---|
| 写入一条热点命令 | 5 秒 | 按“可能已发送”（`.sendUnconfirmed`）；迟到的结果丢弃 |
| 等录音卡回复关闭 | 每次 10 秒，最多 2 次 | 仍未确认就如实说明 |
| 断开热点的蓝牙连接（`end()`） | 10 秒 | 返回，断开在后台继续；其间读清单会得到“忙” |
| 关闭任何一条蓝牙连接 | 10 秒，从第一次要求关闭算起 | 等待的步骤继续，关闭自己继续；关完之前，扫描、连接、读清单和下载都得到“忙” |
| 准备打开热点：问蓝牙是否可用、预留连接 | 30 秒、10 秒 | 按打开失败处理；取消时立即返回 |

`close()` 加上 `end()` 最多约 45 秒。系统蓝牙层的断开另有 5 秒后备时限。这些数值都是估计值。

### 限时收尾覆盖什么

时限放在 `LimitedClosingRadio`，即所有蓝牙连接的来源，不在每个调用方各加一层。
所以结束批次、取消、下载停止、退出、关库、断开和更换密钥，都不会因为一条关不掉的连接一直等下去。
同一条连接无论被要求关闭几次，合计只等一个时限。连接关不掉时，还在等它回复的读取和下载请求也随之失败。

- 到时只是不再等待，**不算已释放**。整个 App 共用一个 `LimitedClosingRadio`，重新扫描时新建的连接对象也看得到这条旧连接。关完之后自动恢复，用户再扫描一次即可。
- 授权、选卡和密钥在开始等待之前就已清除。
- 已入库的录音不受影响；读不到清单时，原件记为“无法确认”。
- 系统一直不说连接已关闭，录音卡就一直显示为没有完成连接，直到重启 App。koe 不猜它已经断开。

这不是整个退出过程的总时限。本机文件和数据库的收尾、钥匙串的询问，不在这里限制。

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
| 底层关闭一直不返回时，结束批次、下载停止、关库、断开仍会结束；旧连接不被复用，放行后可以重新连接 | `givenUpHotspotConnectionHoldsNothingUp`（3 种结束方式）、`stuckConnectionDoesNotHoldUpABluetoothDownload`（2 步）、`stuckConnectionDoesNotHoldUpTheDisconnect`（`StuckClosingTests`）；KoeKit 的 `LimitedClosingRadioTests` |
| 结束批次时，迟到的热点回复不会再结束一次；退出仍会等它 | `lateClosingDoesNotEndTheBatchAgain`、`quittingWaitsForTheRepeatedClosing` |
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
