# Ticket 109 · 重新输入热点名称和密码：验证摘要

同时修正 #108 的三处提示和两个准备期间的问题。**从未连接真实录音卡，从未切换真实网络，也没有读写真实钥匙串。**

| 项目 | 结果 |
|---|---|
| 执行源码 | `0798e98` 跑了全部检查；之后的 `ddcc972` 只增加一个测试，重跑了 App 测试和对应的失败对照 |
| App 测试 | 489 个通过 |
| 共享包、命令行、Python | 773、15、690 个通过（KoeKit 只改了一段注释，没有改命令行和 Python） |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 都能编译；Koe Release 里没有演示内容。KoeProbe 204 个测试通过 |
| 凭据检查 | 没有发现问题 |
| 失败对照 | 163 项，全部按预期失败。其中一项（已经连上后取消，却怀疑密码）在 `0798e98` 上没有被测试发现，`ddcc972` 补了测试 |
| 目标 macOS 26 CI | `0798e98` 全部通过，最终提交的结果写在 PR 里 |

规则见 `apps/apple/KoeApp/README.md` 的“切换到卡热点”。

## 验收对应：#109

| 验收 | 测试 |
|---|---|
| 快传流程和设置里都能重新输入 | `loginCanBeReplacedBeforeTheSwitch`、`settingsShowOnlyTheLoginOfTheConnectedCard`（`NetworkSwitchModelTests`）；`loginCanBeEnteredAgainBetweenTheCheckAndTheSwitch`（`WiFiTransferTests`） |
| 保存成功才替换；取消或失败时保留原来的并说明 | `nothingIsReplacedBeforeTheKeychainAnswers`、`cancelledEntryKeepsTheStoredLogin`、`refusedReplacementKeepsTheStoredLogin`（`HotspotLoginTests`） |
| 不影响其他卡和传输层配置 | `newLoginReplacesOnlyThatOfThisCard` |
| 密码默认遮住，不进状态文字和输出 | `newLoginReplacesOnlyThatOfThisCard`、`stateNeverNamesThePassword` |
| 切换或传输时不能修改 | `lockedLoginIsNotReplaced`、`loginIsLockedDuringTheSwitch`、`downloadLocksTheLoginWhileItRuns` |
| 没有连上时带到重新输入，不自动清除 | `failedJoiningLeadsToTheLogin`、`cancelledJoiningLeadsToTheLogin`；别的原因不怀疑密码：`loginIsNotBlamedForOtherFailures`、`loginIsNotBlamedWhenTheTransferIsCancelled`、`hotspotThatEndsBeforeTheMacJoinsIsNotWaitedFor` |

## 验收对应：#108

| 建议 | 处理 | 测试 |
|---|---|---|
| 不承诺做不到的关闭 | 按连接和切换结果是否还在选择说明 | `noteAboutTheOpenHotspotPromisesOnlyWhatIsPossible`（两种触发）、`openHotspotIsClosedAgainOnlyIfThatIsPossible` |
| 刚确认关闭时退出 | 先记下结果，再断开蓝牙 | `quittingWhileTheConnectionEndsSaysThatTheHotspotIsClosed`、`quittingWhileBluetoothEndsSaysThatTheHotspotIsClosed` |
| “可能还开着”带到下一批 | 保持现状并写明：用户的说明不等于录音卡的确认 | `checkWithoutASavedRecordingSaysSo` |
| 读取钥匙串期间，主按钮和回车键不变成蓝牙 | Wi-Fi 按钮留在原位并停用，列表页和暂停页相同；蓝牙按钮仍可用，位置不变，也不接回车键。准备结束、取消或失败后恢复；因别的原因不能用 Wi-Fi 时照旧只给蓝牙 | `wiFiStaysTheFirstChoiceWhileItIsPrepared`、`wiFiStaysTheFirstActionWhileItIsPrepared`、`bothNoticesAreShownAndNothingStartsByItself`（`WiFiTransferTests`） |
| 取消之后不再弹出录入窗口 | 取消全部、结束下载或改用蓝牙时，连同还没显示的请求一起撤回；不影响之后的请求和已经开始的切换 | `loginIsNotAskedForAfterTheUserChoseOtherwise`（三种做法）、`bluetoothFromTheListTakesTheQuestionForTheLoginBack`（`WiFiTransferTests`）；`withdrawnLoginDoesNotTakeTheNextOneAlong`、`withdrawingTheLoginLeavesASwitchAlone`（`NetworkSwitchModelTests`） |

## 真实的等待

App 里真正使用的等待以前没有测试，因为其他测试都换成了自己的。#74 在 Swift 6.3.3 下出现过一次等待时进程退出，所以补了 `realPauseEndsWhenItIsCancelled`：反复取消真实的等待，每次都要正常结束。目标 CI 上通过。

## 未验证

- 真实录音卡和真实热点：密码错误时系统怎样提示，改正后能否加入。
- 签名版替换钥匙串条目时，系统是否再次询问。
- 系统询问钥匙串授权期间，停用的主按钮和回车键的实际表现（按钮状态只在模型层测试）。
- 1120 × 720、1020 × 560、浅色、深色、键盘和 VoiceOver 的人工查看。
