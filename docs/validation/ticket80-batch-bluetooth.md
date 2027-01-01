# Ticket 80 · 一次授权下载多条录音：验证摘要

## 结论

离线验收已通过本机测试。执行源码 `cc94059`，叠在待合入的 #72、#78 上。此后的提交只增加本文。

- 共享包 679 个、命令行 15 个、KoeProbe 180 个测试方法全部通过。
- KoeProbe 相关的 10 个套件连续运行 10 轮，全部通过。
- iOS 模拟器共享目标、KoeProbe 构建、合同、Python 和凭据检查通过。
- 测试使用真实登记策略、下载队列和 SQLite，只有录音卡是模拟的。环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 失败对照

逐个改坏实现后运行对应测试，20 项全部按预期失败：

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
| 发送前不核对清单 | `aChangeSeenDuringACheckStopsTheRestForGood` 等 |

## 连接次数

每条录音下载前完整核对清单两次，每个清单请求用一条新连接。这是原有规则，本票没有改。

| 卡上录音数 | 下载每条录音的连接数 | 依据 |
|---:|---:|---|
| 2 | 7 | 实测 |
| 6 | 11 | 实测 |
| 100 | 83 | 按公式 `2 × (1 + 2 × ceil(n/5)) + 1` 推算 |

卡上录音多时，核对可能比传输更慢。是否改为每批核对，须另行决定。

## 已知限制

条数相同、某一页已读到改名的录音、随后断连时，结果仍算“未知”，允许明确重试。重试会再次完整核对，所以不会下载错误的录音。

## 未验证

- 真卡上的连续下载和实际耗时。
