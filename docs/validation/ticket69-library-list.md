# Ticket 69 · 本机录音库列表：验证摘要

## 结论

离线验收已通过本机测试。执行源码 `3cfec8f`。此后的提交只增加本文。

- App 测试 70 项全部通过。Koe 的 Release、Debug 构建和 KoeProbe 构建通过，Release 包里没有演示内容。
- 1000 条录音（真实 SQLite）：打开并读取约 0.02 秒，再次读取约 0.01 秒，单次运行。
- 环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 失败对照

逐个改坏实现后运行对应测试，21 项全部按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 没有记录但文件夹已存在，仍然新建 | `libraryWithoutASavedLocationIsNotTakenForAFirstStart` |
| 读不出的记录当成首次启动 | `unreadableLocationIsNotTakenForAFirstStart` 等 4 个 |
| 跟随位置记录的链接 | `locationLinkedToAMissingFileIsNotTakenForAnotherProgram` |
| 原库缺失时重新建库 | `missingLibraryIsNeverReplacedByAnEmptyOne` 等 3 个 |
| 文件夹还在却报告原库缺失 | `folderLackingAFileIsNotCalledMissing` |
| 忽略建库后未确认的状态 | `libraryCreatedWithoutConfirmationIsOpenedAgainNotReplaced` 等 3 个 |
| 允许覆盖已有的位置记录 | `aSavedLocationIsNeverOverwrittenByASecondFirstStart` |
| 损坏报告成没有权限 | `damagedLibraryIsNotAnEmptyOne` 等 4 个 |
| 未经完整检查就说成需要新版 App | `damagedLibraryIsNotAnEmptyOne` |
| 新版 App 建的库报告成损坏 | `libraryMadeByANewerAppIsNotCalledDamaged` 等 2 个 |
| 库内冲突当成请求错误 | `conflictInsideTheLibraryIsNotTakenForAFailedRequest` |
| 完整检查期间另行打开录音库 | `callDuringTheCheckWaitsAndIsNotTakenForAnotherProgram` |
| 录音库换新后，旧请求不重试 | `callStillHoldingTheReleasedLibraryContinuesWithTheNewOne` |
| 退出不等检查结束 | `quittingWaitsForTheCheck` |
| 打开后不再确认状态 | `callWaitingForTheOpeningNeverGetsAReleasedLibrary` 等 2 个 |
| 打开后只确认是否正在退出 | `callWaitingForTheOpeningNeverGetsAReleasedLibrary` |
| 标题已存入却报告失败 | `titleStoredDespiteAFailureCountsAsSaved` |
| 文件缺失显示为正常 | `listedFactsAndFileStatesComeFromTheLibrary` 等 2 个 |
| 极小的文件显示为没有大小 | `onlyAnEmptyFileHasNoSize` |
| 较早的读取覆盖较新的结果 | `olderReadDoesNotReplaceANewerOne` |
| 演示模式打开真实录音库 | `demoCreatesNothing` |

## 已知限制

- 录音没有时长信息，列表显示大小。
- “不在主线程读写”的测试只直接检查了保存位置记录这一步；其余读写由代码结构保证（都在 `LibraryAccess`、`KoeLibrary` 两个 actor 或独立任务中），没有单独测量。
- “没有权限”和“空间不足”合用一页说明，因为 KoeKit 返回同一个结果。
- 位置记录丢失或数据库损坏时，用户还不能在界面里自己恢复，由 #83 处理。

## 未验证

需要人工查看：1000 行滚动、浅色与深色、1120 × 720 与 1020 × 560、键盘、VoiceOver，以及 ⌘Q 退出。
