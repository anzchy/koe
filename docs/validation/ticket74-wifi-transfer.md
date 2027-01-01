# Ticket 74 · Wi-Fi 快传，蓝牙备用：验证摘要

## 结论

**代码还没有编译，测试还没有运行。从未连接真实录音卡，也从未真实切换网络。** 下表的实跑结果由 Root 填写。

| 项目 | 结果 |
|---|---|
| 执行源码 | 待填 |
| App 测试 | 待填 |
| 共享包、命令行、Python | 待填 |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 待填 |
| 凭据检查 | 待填 |
| 失败对照 | 待填 |
| 环境 | 待填；目标 macOS 26 CI 尚未运行 |

## 方案

下载沿用 `DownloadModel`，切换沿用 `NetworkSwitchModel`，热点和传输用 KoeKit 的 `HotspotController`、`WiFiDownloadSource`。规则见 `apps/apple/KoeApp/README.md` 的“Wi-Fi 快传”。

KoeKit 有三处小改动：公开取得热点控制的方法；批准时要求热点与核对清单属于同一次授权；“开”之后紧接着“关”不算打开。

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
| 批准过期单独显示，重新核对后成功，不重启 | `expiredCheckIsNotAnInterruptionAndCanBeRepeated`、`anExpiredApprovalIsReplacedByANewOneWithoutARestart`（KoeKit） |
| 明确确认后才改用蓝牙；已入库的不重传 | `bluetoothNeedsItsOwnConsentAndSendsNothingTwice`、`bluetoothIsNotOfferedWhileTheNetworkIsWatched` |
| 待登记、未发布的文件 | `savedFileIsOnlyRegisteredAgain`、`unpublishedFileStaysToBeCheckedAndIsNeverPublished` |
| 每一步都能取消 | `everyStepCanBeCancelled`（8 步）、`oneRecordingCanBeLeftOut` |
| 退出顺序；强退后两条提示都在 | `quittingStopsTheTransferBeforeTheHotspotAndTheLibrary`、`bothNoticesAreShownAndNothingStartsByItself` |
| 热点未确认关闭、蓝牙中途断开 | `unconfirmedClosingKeepsTheOriginalsToBeChecked`、`lostBluetoothEndsTheTransferAfterTheCurrentRecording` |
| 演示模式覆盖全部状态 | `NetworkDemoTests`、`DownloadDemoTests` |

测试用模拟卡、本机回环上的合成文件服务和隔离文件夹里的真实录音库。每个测试限时 1 分钟。

## 取舍

- **任何一次失败都结束这次快传。** 先关热点、核对原件，再让用户选择，不停在卡热点上等待。
- **过期要等热点打开后才能发现。** KoeKit 没有更早的检查；发现后不请用户加入，直接关闭。
- **没有承诺速度。** #8 的测量没有完成，界面只说适合较长或较多的录音。
- **传输中蓝牙断开时，** 正在传的一条可以完成并入库，后面的不再请求。

## 未验证

- 真实录音卡、真实热点和真实网络切换；热点打开期间蓝牙连接能否一直保持。须单独授权，由 #75 执行。
- 关闭热点后，卡多久能重新接受蓝牙连接并读出清单。
- 本地网络权限的提示、拒绝和允许后重试。
- 2 分钟的核对有效期对首次输入热点密码是否够用。
- 1120 × 720、1020 × 560、浅色、深色、键盘和 VoiceOver 的人工查看。
