# Ticket 78 · KoeKit 的 App 接口：验证摘要

## 结论

离线验收已通过本机测试。功能源码 `bb321d5`，基于 master `5f74385`；之后只改了 `recordings()` 的写法（见下），并重跑了全部门禁。

- 共享包 618 个、命令行 15 个、KoeProbe 180 个测试方法全部通过。共享包新增 20 个，原有方法一个没少；KoeProbe 数量不变。
- KoeProbe 中与取消、切换、恢复和计时有关的 10 个套件连续运行 10 轮，全部通过。
- iOS 模拟器共享目标、KoeProbe 构建、合同和凭据检查通过。Python 662 项通过。
- 环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 实测耗时

真实 SQLite，各 1000 条，单次运行：

| 读取 | 耗时 |
|---|---|
| 录音列表，含文件状态 | 约 0.25 秒 |
| 批次列表 | 约 0.06 秒 |

## 目标 CI 首次失败与处理

首次目标 CI 使用 Xcode 26.6（Swift 6.3.3），`KoeStore` 编译失败；CI 不公开编译输出。本机逐个表达式计时后，只有 `recordings()` 的链式排序异常：Swift 6.4.4 也要推断 2.9 秒，其余都在 0.1 秒内。现已拆成写明类型的几步，排序规则不变。是否解决以目标 CI 为准。

## 失败对照

逐个改坏实现后运行对应测试，6 项全部按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 文件缺失当成待核对 | `missingFileIsDistinctFromFileNeedingReview` 等 3 个 |
| 取最早而不是最新的登记 | `repeatedRegistrationIsOneRecordingUsingTheLatestCopyAndCurrentTitle` |
| 忽略已保存、待登记的文件 | `cancelledAttemptWithASavedFileAwaitingRegistrationIsUnfinished` |
| 忽略录音库的实际登记 | `actualRegistrationOutranksAJournalThatNeverRecordedTheEnd` |
| 换卡后不记录身份变化 | `anotherCardDuringTheGrantIsReportedAsAnIdentityChange` |
| 断开后仍保留下载授权 | `onlyTheAuthorizedRecordingIsRequestedAndItsGrantEndsWithTheConnection` |

## 已知限制

- `present` 只表示文件在、类型和大小相符，没有校验内容。
- 走正式登记流程时，一次蓝牙连接目前只能下载一条录音。由 #80 处理。
- 还没开始就取消的条目不会写入任务历史，所以它所在的批次会一直显示为未结束。
- 批次没有时间字段，只能按创建先后排序。

## 未验证

- 真卡连接、读取清单和下载。移动后的代码只用模拟卡测试。
