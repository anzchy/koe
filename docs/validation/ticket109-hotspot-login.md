# Ticket 109 · 重新输入热点名称和密码：验证摘要

同时修正 #108 的三处提示。**从未连接真实录音卡，从未切换真实网络，也没有读写真实钥匙串。**

| 项目 | 结果 |
|---|---|
| 执行源码 | 待填 |
| App 测试 | 待填 |
| 共享包、命令行、Python | 待填（没有改 KoeKit、命令行和 Python） |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 待填 |
| 凭据检查 | 待填 |
| 失败对照 | 待填 |
| 目标 macOS 26 CI | 待填 |

规则见 `apps/apple/KoeApp/README.md` 的“切换到卡热点”。

## 验收对应：#109

| 验收 | 测试 |
|---|---|
| 快传流程和设置里都能重新输入 | `loginCanBeReplacedBeforeTheSwitch`、`settingsShowOnlyTheLoginOfTheConnectedCard`（`NetworkSwitchModelTests`）；`loginCanBeEnteredAgainBetweenTheCheckAndTheSwitch`（`WiFiTransferTests`） |
| 保存成功才替换；取消或失败时保留原来的并说明 | `nothingIsReplacedBeforeTheKeychainAnswers`、`cancelledEntryKeepsTheStoredLogin`、`refusedReplacementKeepsTheStoredLogin`（`HotspotLoginTests`） |
| 不影响其他卡和传输层配置 | `newLoginReplacesOnlyThatOfThisCard` |
| 密码默认遮住，不进状态文字和输出 | `newLoginReplacesOnlyThatOfThisCard`、`stateNeverNamesThePassword` |
| 切换或传输时不能修改 | `lockedLoginIsNotReplaced`、`loginIsLockedDuringTheSwitch`、`downloadLocksTheLoginWhileItRuns` |
| 没有连上时带到重新输入，不自动清除 | `failedJoiningLeadsToTheLogin`、`cancelledJoiningLeadsToTheLogin`、`loginIsNotBlamedForOtherFailures` |

## 验收对应：#108

| 建议 | 处理 | 测试 |
|---|---|---|
| 不承诺做不到的关闭 | 按连接和切换结果是否还在选择说明 | `noteAboutTheOpenHotspotPromisesOnlyWhatIsPossible`（两种触发）、`openHotspotIsClosedAgainOnlyIfThatIsPossible` |
| 刚确认关闭时退出 | 先记下结果，再断开蓝牙 | `quittingWhileTheConnectionEndsSaysThatTheHotspotIsClosed`、`quittingWhileBluetoothEndsSaysThatTheHotspotIsClosed` |
| “可能还开着”带到下一批 | 保持现状并写明：用户的说明不等于录音卡的确认 | `checkWithoutASavedRecordingSaysSo` |

## 未验证

- 真实录音卡和真实热点：密码错误时系统怎样提示，改正后能否加入。
- 签名版替换钥匙串条目时，系统是否再次询问。
- 1120 × 720、1020 × 560、浅色、深色、键盘和 VoiceOver 的人工查看。
