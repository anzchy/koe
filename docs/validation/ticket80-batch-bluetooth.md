# Ticket 80 · 一次授权下载多条录音：验证摘要

## 结论

离线验收已通过本机测试。执行源码 `8097a3f`，叠在待合入的 #72、#78 上。此后的提交只修改本文。

- 共享包 693 个、命令行 15 个、KoeProbe 180 个测试方法全部通过。
- KoeProbe 相关的 10 个套件连续运行 10 轮，全部通过。
- iOS 模拟器共享目标、KoeProbe 构建、合同、Python 和凭据检查通过。
- 测试使用真实登记策略、下载队列和 SQLite，只有录音卡是模拟的。环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 失败对照

逐个改坏实现后运行对应测试，26 项全部按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 用第一个会话代表整批（原缺陷） | `oneAuthorizationDownloadsAndRegistersEveryRecording` 等 |
| 不重读清单 | `aChangedCardStopsTheRestForGood` 等 |
| 断开或读不到当成未变 | `anUnreachableCardPausesTheBatchAndARetryChecksAgain` |
| 读完变化的清单后授权仍有效 | `aChangedCardStopsTheRestForGood` |
| 断开后保留授权 | `aReviewEndsWithItsAuthorization` 等 |
| 结束下载时不核对授权编号 | `finishingAnotherAuthorizationKeepsTheCurrentOne` |
| 授权核对期间断开仍给授权 | `aDisconnectDuringTheAuthorizationCheckLeavesNoAuthorization` |
| 断开后仍写入密钥 | `aDisconnectBeforeTheKeysAreInstalledEndsTheConnectionAttempt` |
| 不识别发布残留的第二个文件名 | `leftoverPublicationNameDoesNotMakeAGoodRecordingNeedReview` |
| 接受任何第二个文件名 | 同上，以及 `missingFileIsDistinctFromFileNeedingReview` |
| 登记行不限大小 | `rowsThatASingleLookupRefusesAreNotListed` |
| 核对途中发现条数变化后不作废授权 | `aChangeSeenDuringACheckStopsTheRestForGood` 等 |
| 不与授权时的条数比较 | 同上 |
| 同一回复里的矛盾条数当成读不全 | `aChangeSeenDuringACheckStopsTheRestForGood` |
| 作废前不核对授权编号 | `aLateCountOfAnEarlierAuthorizationDoesNotEndTheCurrentOne` |
| 已作废的核对器仍去连卡 | `anEndedReviewRefusesWithoutConnecting` |
| 用卡的编号代替连接代次 | `aReconnectDuringTheAuthorizationCheckRefusesTheEarlierAuthorization` |
| 连接的最后一次核对后不确认是否已取消 | `aDisconnectDuringTheLastConnectionCheckEndsTheAttempt` |
| 普通读清单也套用核对规则 | `aPlainSnapshotStillReadsAChangedList` |
| 发送前不做任何核对，或只查会话、不读清单（2 项） | `aListChangedAfterTheIntentRequestsNothingAndCanBeChosenAgain` 等 |
| 开始登记时又读了一次卡 | `oneAuthorizationDownloadsAndRegistersEveryRecording` 等 |
| 开始登记时不检查授权或会话已失效 | `anEndedAuthorizationIsRefusedBeforeTheIntentWithoutConnecting` |
| 不记录发送前的拒绝原因 | `aListChangedAfterTheIntentRequestsNothingAndCanBeChosenAgain` 等 2 个 |
| 没有凭据的意图使已取消的任务变回未完成 | `cancelledAttemptWithOnlyAnIntentStaysFinishedAfterReconciliation` |
| 有凭据、待核对的文件被当成已完成 | `cancelledAttemptWithAReceiptAwaitingReviewIsUnfinished` |

## 连接次数

每条录音只在发送下载请求前完整核对一次清单，每个清单请求用一条新连接。开始登记时只检查授权和会话是否仍有效，不连卡。

卡上有 `n` 条录音时，清单分 `ceil(n/5)` 页。先读一次条数，再对每页各读一次内容、一次条数，最后下载用一条连接：

`1 + 2 × ceil(n/5) + 1`

| 卡上录音数 | 下载每条录音的连接数 | 原来 | 依据 |
|---:|---:|---:|---|
| 2 | 4 | 7 | 实测 |
| 6 | 6 | 11 | 实测 |
| 100 | 42 | 83 | 按公式推算 |

卡上录音多时，核对仍可能比传输更慢。

## 清单变化时的结果

变化在登记意图写入之后、发送之前发现。此时不发下载请求，任务历史以失败结束，意图没有凭据，剩余录音停止。用户重新读取清单并选择后，可以再次下载这条录音。已入库的录音和标题不变。

## 已知限制

以下情况结果仍算“未知”，允许明确重试。重试会再次完整核对；收齐后才到的矛盾回复看不到，见 [#90 的验证文档](ticket90-list-speed.md)。

- 条数相同，某一页已读到改名的录音，随后断连。
- 读完条数后、读某一页前删掉一条录音，这一页少一条，按“读不全”处理。

同一回复里的剩余空间前后不同，即使条数没变，也会结束授权，须重新选择。录音进行中真卡是否会这样回复，还没有验证。

核对通过后，下载还要重新连接并认证一次。清单在这段时间内的变化不会被发现；下载请求仍只指定已确认的文件名和大小。

## 未验证

- 真卡上的连续下载和实际耗时。
