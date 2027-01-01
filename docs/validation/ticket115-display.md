# Ticket 115 · 修正显示问题：验证摘要

只改显示，不改连接、下载、切换网络和入库的规则。全部用演示数据和离屏渲染检查，**没有连接录音卡，没有切换网络，也没有读写真实钥匙串。**

| 项目 | 结果 |
|---|---|
| 执行源码 | 待填（最终提交） |
| App 测试 | 待填 |
| 设计值检查、Swift 测试等待检查 | 通过 |
| 失败对照 | 待填 |
| Koe Release、KoeProbe、共享包、全部 Python 测试 | 待填 |
| 目标 macOS 26 CI | 待填 |
| 改动前后的图由人工确认 | 待填 |

## 验收对应

| 验收 | 处理 | 测试 |
|---|---|---|
| 底部提示条完整显示，内容不高于窗口 | 去掉 `fixedSize`。它让文字按极窄的宽度计算最小高度，把内容撑到 908 高。“不能播放”的页面有同样的问题（674 高，窗口 612），一并修正 | `everyPageFitsTheSmallestWindow`（各类演示页面）、`stripIsCompletelyInsideTheWindow`（`LayoutTests`） |
| 次要文字对比度 4.5:1，规范统一 | 改用 `text.secondary`；选中行仍用系统样式。规范 §3.1、§3.4 一致，检查拒绝直接写 `.secondary` | `secondaryTextIsReadableOnEveryBackground`（`DesignTests`）、`test_pale_secondary_text_is_found`、`test_app_views_use_only_design_values`（`tests/test_design_tokens.py`） |
| 清单不完整或超时，不提示可以选择 | 保留事实，只在能选择时才说可以选择 | `incompleteListOffersNothingToSelect`（`CardListModelTests`） |
| “可以下载 N 条”正确，单位相同 | 只数能选的，包括本机文件缺失的；上限写 134.2 MB，实际上限没有改 | `summaryCountsWhatCanBeDownloaded`、`sizeLimitComesFromKoeKitAndIsExplained` |
| 关闭热点、核对整批原件时不显示单条 | 改为“已入库 N 条，共 N 条”；停止时和热点没确认关闭时也一样 | `stepsForTheWholeBatchNameNoSingleRecording`、`stepsForOneRecordingNameIt`（`DownloadTextTests`） |
| 加入热点的几种状态不互相矛盾 | 标题、说明和“Mac 网络”都按具体状态写；确定没打开过热点时，标题写“卡热点没有打开” | `joiningStatesDoNotContradictThemselves`、`hotspotThatWasNeverOpenedIsNotDoubted`（`NetworkSwitchTextTests`） |
| 主按钮与说明一致 | 没有开始的页面，按钮写“返回录音卡”；录音库占用先请用户重试，不行再退出；热点没确认关闭时，按钮写“核对卡上原件” | `mainButtonDoesWhatTheNoteAsksFor`（`DownloadTextTests`） |
| 进度左对齐；暂停或失败有图标 | 提示条和切换网络的窗口里都左对齐 | `everyLineOfTheStripStartsAtTheLeft`、`stripMarksOnlyWhatNeedsAttention`、`onlyProblemsAreMarked` |
| “Wi-Fi”不断行 | 显示时换成不换行连字符，VoiceOver 仍读原文 | `wiFiIsNotBrokenAcrossLines`、`wiFiStaysInOnePiece` |
| 钥匙串提示有图标 | 改用带三角图标的提示 | `loginProblemsHaveASymbol` |
| 占位字左对齐；看得出哪里可以输入 | 密钥表单左对齐；热点的两个输入框加边框 | `placeholderOfASecretStartsAtTheLeft`、`loginIsEnteredInVisibleFields` |
| 只有一个“在访达中显示” | 去掉播放条里的那个 | `damagedFileIsNotOfferedInTheFinderTwice`（`PlaybackAppTests`） |
| 另外发现：原件异常时显示了另一条录音 | 每次核对都查看所有原件，出问题的不一定是刚下载的那条。现在显示出问题的那条 | `originalThatGoesMissingLaterIsAnomalous`（`DownloadTests`） |
| 前台验收发现：“改用蓝牙下载？”按 Esc 关不掉 | 系统弹窗的一个按钮只能有一个快捷键，给了回车就没有 Esc；不给回车，系统会把“用蓝牙下载”当成默认按钮。现在“取消”仍是默认按钮，Esc 和 ⌘. 由 `QuestionKeys` 转给它 | `escapeDeclinesBluetooth`、`returnDeclinesBluetooth`、`otherKeysLeaveTheQuestionOpen`（`SheetTests`） |
| 前台验收发现：切换窗口开着时 ⌘Q 没有反应 | 只允许这个窗口开着时退出，走到 `AppQuitter` 原有的询问；修改标题等窗口不变 | `quittingAsksOverTheWindowOfTheSwitch`、`titleEditorStillKeepsTheAppOpen`（`SheetTests`） |
| 只有 1 条超过上限时，说明也通顺 | “它们仍在卡上”改为“原件仍在卡上” | `sizeLimitReadsWellForOneAndForMore`（`CardListModelTests`） |
| 演示下载中，设置里不能更换密钥和配置 | 演示的录音卡在下载进行中也标为正在下载 | `runningDownloadLocksWhatIsStored`（`CardDemoTests`） |

## 未验证

- 在前台按真实的 ⌘Q、Esc、⌘. 和回车。隐藏的窗口里，系统不会因为弹窗而拦住退出，所以测试只确认切换窗口允许退出、询问会出现、选“继续处理”后窗口和切换不变；回车只确认默认按钮是“取消”，并且点它有效。

- 在真窗口里点“重新登记”“知道了”。隐藏的窗口收不到模拟点击，所以测试只确认提示条完整地在窗口内。
- 哪些页面用了 `Text.wrapping`：测试只覆盖这个函数，各页靠对照图确认。
- 活动窗口中选中行的颜色、VoiceOver、系统“增强对比度”。
