# Ticket 114 · 键盘与 VoiceOver：验证摘要

**没有用 VoiceOver 实听，也没有在真实窗口里按过键。** 下面的“会读”，指 App 在该读的时候把正确的文字交给系统，且只交一次。系统怎样读、是否打断，要由人工确认。

本机是 macOS 27.0.1、Swift 6.4.4，不代替目标 CI。没有连接录音卡，没有读写真实钥匙串，没有切换网络。

| 项目 | 结果 |
|---|---|
| 执行源码 | 待填 |
| App 测试 | 待填 |
| 共享包、命令行、Python | 待填 |
| Koe Release、Koe Debug 编译 | 待填 |
| 凭据检查 | 待填 |
| 失败对照 | 待填 |
| 目标 macOS 26 CI | 以 PR #116 的检查为准 |

规则见 `apps/apple/KoeApp/README.md` 的“快捷键”和“朗读（VoiceOver）”。

## 怎样测试

- `AnnouncementTests`：在什么情况下读哪句话。
- `AccessViewTests`：把真实的视图放进不显示的窗口，按键直接交给这个窗口，并记下交给 VoiceOver 的文字。用来确认视图真的接上了、没有重复，以及焦点落在哪个输入框。

## 验收对应

| 验收 | 测试 |
|---|---|
| 密钥没能存好、配置导入失败会读，不和“已连接”互相打断 | `connectionAndRefusedKeychainAreOneSentence`、`connectionIsNotReadBeforeTheKeychainAnswers`、`importedConfigurationIsReadWithItsResult`；下载期间：`keychainThatRefusesDuringADownloadIsRead`、`anotherRefusalDuringADownloadIsRead`；只开着设置：`settingsReadTheKeychainsAnswerWhileTheyAreAlone`、`onlyOneOfTwoWindowsReadsTheCard` |
| 标题保存失败会读，焦点回到标题框 | `refusedTitleIsReadAndTheFieldGetsTheFocusBack`；录音库同时打不开时先后读：`libraryThatCannotBeOpenedIsNamedOnce` |
| 不能播放或中途停止会读原因，再次失败也读 | `playbackFailureIsExplained`、`libraryAndPlaybackProblemsAreReadOnce`、`sameFailureOnceMoreIsNews` |
| 点“完成”后记录没能清除会读 | `markerThatRemainsIsReadEachTime`、`failedClearingIsReadInTheWindowOfTheSwitch`；一直清不掉时也能收起窗口、结束这一批：`batchCanBeEndedWhileTheMarkerCannotBeCleared` |
| 下载中按 Esc 不取消整批，⌘. 和按钮仍可取消 | `escapeDoesNotEndADownload`、`escapeOnlyEndsASwitchBeforeItsTransfer`（弹窗里的“停止传输”同样会结束整批，也去掉了 Esc）、`menuDoesNotEndTheBatchBehindTheWindow` |
| 停在录音库页也会读连接情况，不重复 | `libraryPageHearsOfTheCardOnce`、`cardPageDoesNotReadItTwice`、`failedConnectionAndLossAreNamed`、`disconnectingIsReadOnce`、`downloadSpeaksForItsConnection`；连接一直关不掉时不说“已断开”：`StuckClosingTests` |
| 热点名称和密码第一次存好、钥匙串读不到会读 | `firstStoredLoginIsRead`、`firstStoredLoginIsReadOnce`、`unreadableLoginIsReadWithTheStep`、`loginThatCannotBeReadIsReadInTheSettings`、`onlyOneWindowReadsTheLogin`；再次失败：`sameFailureOfTheLoginOnceMoreIsNews` |
| 录音库打不开、上次下载中断各读一次，中断提示读过不再重读 | `libraryAndPlaybackProblemsAreReadOnce`、`interruptedDownloadIsReadOnce`、`interruptedDownloadIsReadWhenItCanBeReached` |
| ⌘⇧A 之后读选了几条 | `selectingAllNewSaysHowMany`（测文字；菜单和按钮的调用靠代码检查） |
| 停用的“更换密钥…”“更换…”写明原因 | `lockedValuesSayWhy`（测原因；设置页的显示靠代码检查） |
| 热点名称里按回车移到密码 | `returnInTheNameGoesOnToThePassword` |
| 播放条有描边，增强对比度时更明显 | `playbackBarHasAnEdgeThatStandsOutWithMoreContrast` |
| 切换窗口开着时 ⌘. 不结束整批 | `menuDoesNotEndTheBatchBehindTheWindow`（测停用条件；菜单的按键没有实测） |
| 安装说明写明停止传输的后果 | `docs/install-0.0.1.md` 的“Wi-Fi 快传” |
| 失败用高优先级 | `whatHasFailedIsImportant`、`failuresAreNotCutOff` |
| 朗读内容不含密钥、密码和设备标识 | `nothingReadContainsASecret` |

## 已知限制

- 主窗口关着时，下载、录音库和播放的结果不读。录音卡的结果由设置读，但设置也要开着。
- 下载以同样的原因再次暂停时，如果中间状态短到界面来不及更新，可能少读一次。
- 钥匙串还没答复就断开录音卡，或下载先结束了，之后密钥没能存好时，页面不提示，也不读。改动前同样如此。
- 上次下载中断的提示被切换窗口挡住时不读，窗口关闭、提示露出来后再读。

## 未验证

- VoiceOver 的实际朗读、连续两句是否打断、高优先级是否有效。
- 真实窗口中的焦点位置、焦点框，以及切换步骤后焦点落在哪里（#114 之外，等人工查看）。
- 切换窗口开着时，⌘. 会不会被系统当作 Esc 交给窗口里的“取消”。
- 系统设置打开“增强对比度”后的实际画面：测试里直接指定了这个状态。
