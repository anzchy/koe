# Ticket 115 · 修正显示问题：验证摘要

改的是显示、说法和两处按键，不改连接、下载、切换网络和入库的规则。切换窗口开着时 ⌘Q 现在能退出，退出前的询问和收尾沿用原来的规则。全部用演示数据和离屏渲染检查，**没有连接录音卡，没有切换网络，也没有读写真实钥匙串。**

| 项目 | 结果 |
|---|---|
| 执行源码 | `b82157d`（#114 与 #115 合在一起）；之后只改了验证文档 |
| App 测试 | 567 项通过 |
| 设计值检查、Swift 测试等待检查 | 通过 |
| 失败对照 | 两张票共 88 项，全部按预期失败 |
| Koe Release、KoeProbe、共享包、命令行、Python | Release 编译通过；204、773、15、782 项测试通过 |
| 目标 macOS 26 CI | 以 PR #117 的检查为准 |
| 前台验收 | 演示版，两轮，见下文 |
| 改动前后的图由人工确认 | 还没有 |

## 验收对应

| 验收 | 处理 | 测试 |
|---|---|---|
| 底部提示条完整显示，内容不高于窗口 | 去掉 `fixedSize`。它让文字按极窄的宽度计算最小高度，把内容撑到 908 高。“不能播放”的页面有同样的问题（674 高，窗口 612），一并修正 | `everyPageFitsTheSmallestWindow`（各类演示页面）、`stripIsCompletelyInsideTheWindow`（`LayoutTests`） |
| 次要文字对比度 4.5:1，规范统一 | 改用 `text.secondary`；选中行仍用系统样式。规范 §3.1、§3.4 一致，检查拒绝直接写 `.secondary` | `secondaryTextIsReadableOnEveryBackground`（`DesignTests`）、`test_pale_secondary_text_is_found`、`test_app_views_use_only_design_values`（`tests/test_design_tokens.py`） |
| 清单不完整或超时，不提示可以选择 | 保留事实，只在能选择时才说可以选择 | `incompleteListOffersNothingToSelect`（`CardListModelTests`） |
| “可以下载 N 条”正确，单位相同 | 只数能选的，包括本机文件缺失的；上限写 134.2 MB，实际上限没有改 | `summaryCountsWhatCanBeDownloaded`、`sizeLimitComesFromKoeKitAndIsExplained` |
| 关闭热点、核对整批原件时不显示单条 | 改为“已入库 N 条，共 N 条”；停止时和热点没确认关闭时也一样 | `stepsForTheWholeBatchNameNoSingleRecording`、`stepsForOneRecordingNameIt`（`DownloadTextTests`） |
| “还剩 N 条”包括刚失败的那条，与“改用蓝牙下载？”里的条数相同 | 以前最后一条失败时显示“还剩 0 条”。已跳过、待登记、已收完待核对的仍不算 | `stepsForOneRecordingNameIt`、`bluetoothQuestionCanBeLookedAt`（`DownloadDemoTests`）、`failedRecordingIsLeftUntilItIsSkipped`（`DownloadTests`） |
| 再用一次 Wi-Fi 快传时，传输前的步骤不显示上次失败的那条 | 核对清单、等待切换、没有切换、核对过期说的都是整批，只显示条数 | `anotherSwitchNamesNoSingleRecording`（`DownloadDemoTests`）、`anotherSwitchIsAboutAllThatAreLeft`（`WiFiTransferTests`） |
| 加入热点的几种状态不互相矛盾 | 标题、说明和“Mac 网络”都按具体状态写；确定没打开过热点时，标题写“卡热点没有打开” | `joiningStatesDoNotContradictThemselves`、`hotspotThatWasNeverOpenedIsNotDoubted`（`NetworkSwitchTextTests`） |
| 主按钮与说明一致 | 没有开始的页面，按钮写“返回录音卡”；录音库占用先请用户重试，不行再退出；热点没确认关闭时，按钮写“核对卡上原件” | `mainButtonDoesWhatTheNoteAsksFor`（`DownloadTextTests`） |
| 进度左对齐；暂停或失败有图标 | 提示条和切换网络的窗口里都左对齐 | `everyLineOfTheStripStartsAtTheLeft`、`stripMarksOnlyWhatNeedsAttention`、`onlyProblemsAreMarked` |
| “Wi-Fi”不断行 | 显示时换成不换行连字符，VoiceOver 仍读原文 | `wiFiIsNotBrokenAcrossLines`、`wiFiStaysInOnePiece` |
| 钥匙串提示有图标 | 改用带三角图标的提示 | `loginProblemsHaveASymbol` |
| 占位字左对齐；看得出哪里可以输入 | 密钥表单左对齐；热点的两个输入框加边框 | `placeholderOfASecretStartsAtTheLeft`、`loginIsEnteredInVisibleFields` |
| 只有一个“在访达中显示” | 去掉播放条里的那个 | `damagedFileIsNotOfferedInTheFinderTwice`（`PlaybackAppTests`） |
| 另外发现：原件异常时显示了另一条录音 | 每次核对都查看所有原件，出问题的不一定是刚下载的那条。现在显示出问题的那条 | `originalThatGoesMissingLaterIsAnomalous`（`DownloadTests`） |
| 前台验收发现：“改用蓝牙下载？”按 Esc 关不掉 | 系统弹窗的一个按钮只能有一个快捷键，给了回车就没有 Esc；不给回车，系统会把“用蓝牙下载”当成默认按钮。现在“取消”仍是默认按钮，Esc 和 ⌘. 由 `QuestionKeys` 转给它 | `escapeDeclinesBluetooth`、`returnDeclinesBluetooth`、`otherKeysLeaveTheQuestionOpen`；别的窗口、长按、视图移除后：`keysBelongToTheWindowTheyArePressedIn`、`heldKeyDeclinesOnlyOnce`、`removedQuestionNoLongerListens`（`SheetTests`） |
| 前台验收发现：切换窗口开着时 ⌘Q 没有反应 | 只允许这个窗口开着时退出，走到 `AppQuitter` 原有的询问；修改标题等窗口不变 | `quittingAsksOverTheWindowOfTheSwitch`、`titleEditorStillKeepsTheAppOpen`（`SheetTests`） |
| 只有 1 条超过上限时，说明也通顺 | “它们仍在卡上”改为“原件仍在卡上” | `sizeLimitReadsWellForOneAndForMore`（`CardListModelTests`） |
| 演示下载中，设置里不能更换密钥和配置 | 演示的录音卡在下载进行中也标为正在下载 | `runningDownloadLocksWhatIsStored`（`CardDemoTests`） |

## 前台验收

2027-01-01，macOS 27.0.1，用演示版在真实窗口里操作。操作者是没有参与开发的代理，只判断、不改代码；关键截图由 Root 另外核对过。这不代替录音卡、VoiceOver 和人工看图。

| 轮次 | 提交 | 结果 |
|---|---|---|
| 第一轮 | `9dd9587` | 不通过：“改用蓝牙下载？”按 Esc 关不掉；切换窗口开着时 ⌘Q 没有反应。其余做过的项目通过 |
| 第二轮 | `8b77bf5` | 上面两处和相关的共 7 项，全部通过 |

通过的主要项目：

- 最小窗口里，中断提示条的文字和按钮完整可见，点“知道了”后消失。
- 播放、修改标题、卡上录音的键盘选择，Esc、空格和回车的作用与 README 一致。
- 热点名称里按回车移到密码；输入框看得出来；钥匙串提示有图标。
- 传输中 Esc 和 ⌘. 都不停止，“停止传输”可用。记录清不掉时，可以点“稍后处理”离开窗口。
- 清单不完整时不提示可以选择；超限说明和条数正确；整批步骤不显示单条录音。
- 下载中，设置里的更换按钮停用并写明原因。

第二轮之后又改了条数和朗读（`b82157d`），没有改按键和布局，所以没有再做前台验收。

系统的“键盘导航”没有打开，所以没有用 Tab 操作播放按钮和进度条。

## 未验证

- “重新登记”的实际效果：演示里点了没有变化。
- 哪些页面用了 `Text.wrapping`：测试只覆盖这个函数，各页靠对照图确认。
- 活动窗口中选中行的颜色、VoiceOver、系统“增强对比度”。
