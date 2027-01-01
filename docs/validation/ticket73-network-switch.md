# Ticket 73 · 切换到卡热点并恢复原网络：验证摘要

## 结论

首轮审核后的整改已通过全部本机离线检查。**从未真实切换过网络，这部分待验。**

| 项目 | 首轮（`996f549`） | 整改后（`ae46052`） |
|---|---|---|
| App 测试 | 300 个通过，其中本票新增 67 个 | 317 个通过，其中本票新增 84 个 |
| 共享包、命令行、Python | 399 + 322、15、690 个测试通过 | Python 690 个测试通过；共享包和命令行没有改动，没有重跑 |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 都能编译；Release 中没有演示内容 | Koe Release、Koe Debug、KoeProbe 能编译；Release 中没有演示内容；iOS 共享包没有改动，没有重跑 |
| 凭据检查 | 通过 | 通过 |
| 失败对照 | 28 项，全部按预期失败 | 48 项，全部按预期失败 |
| 环境 | macOS 27.0.1、Swift 6.4.4 | 同左。目标 macOS 26 CI 尚未运行 |

首轮的整套检查在 `d821de2`，之后两次小改动都重跑了 App 测试。

会等待信号的三组测试（切换流程、热点密码、演示）都有 1 分钟时限。首轮漏了演示这一组。其余三组没有等待。

## 方案

采用 #79 建议的手动引导加自动检测。App 不加入、不断开网络，不开关 Wi-Fi，不读网络名称，不申请定位权限。规则见 `apps/apple/KoeApp/README.md` 的“切换到卡热点”。

## 验收对应

| 验收 | 测试 |
|---|---|
| 手动引导，检测已连上、已离开 | `switchRunsInOrderAndReportsEachResultSeparately`、`addressAloneIsNotCalledConnected`、`oldAddressAfterClosingIsNotTheResult` |
| 切换前记录；成功、失败、取消、强退都有恢复路径 | `markerThatCannotBeWrittenStopsTheSwitch`、`hotspotThatDidNotOpenIsStillClosedAndChecked`、`cancellingAnyStepClosesTheHotspotAndChecks`、`startAfterAnInterruptedSwitchChecksAndAsks` |
| 三项结果分开，不互相推断 | `resultsAreIndependent`、`leavingTheCardIsNotGuessed`、`originalNetworkWithoutANameIsAtMostLikely` |
| 失败时提供手动步骤和重新检查，不反复切换 | `failedReturnStopsAndCanBeCheckedAgain`、`manualStepsFitTheResult`、`appNeverNamesJoinsOrSwitchesANetwork` |
| 读不到状态时不下结论，也不清除标记 | `failedReadingIsNotAnAbsence`、`answerThatTheAddressContradictsIsNotBelieved`、`unreadableStateDecidesNothing`、`failedReadingKeepsTheMarker` |
| 不在用户不知情时联系同网段的其他设备 | `similarNetworkThatDroppedAndCameBackIsNotContacted`、`networkThatMayBeTheUsersOwnIsNotContacted`、`oneRequestAllowsOneCheck` |
| 退出说明与实际一致 | `quittingAsksAnUnconfirmedHotspotToCloseAgain`、`quittingAfterAnInterruptedSwitchPromisesNothing`、`quitNoticePromisesOnlyWhatHappens` |
| 离线测试覆盖全部状态 | `everyStepCanBeLookedAt`、`everyResultCanBeLookedAt` |

## 取舍

- **没有网络名称，就不说“已恢复原网络”。** 网段和网关相同时写“很可能已恢复”，标记保留到用户点“完成”。
- **家里网络与卡同网段时，恢复结果总是“无法判断”，** 由用户核对后结束。
- **只有原来连着其他网段时才自动核对。** 原网络与卡同网段，或原来 Wi-Fi 关闭、未加入时，都等用户点“我已加入”，代价是多点一下。
- **“互联网”一项只引用系统的判断。** 它不证明能打开网站，因为核实就要访问外部网站。
- **同时打开多块 Wi-Fi 网卡时不开始。** 没有依据判断用户指的是哪一块。
- **疑似 VPN 只提醒，不阻止。** 检测可能误报，只用 IPv6 的 VPN 也可能漏报。

## 时间数值

以下都是估计值，没有实测依据：开始前连续 3 次读数相同，结束时连续 10 次，等系统连回 45 秒，等用户加入 300 次读数（约 5 分钟）。每秒读一次。

## 读取出错时的剩余风险

CoreWLAN 出错时也会返回“关闭”或“未加入”。网卡还有普通 IPv4 地址时，koe 能发现矛盾并按“读不到”处理；下面的情况仍分不出来：

- 出错时网卡没有 IPv4 地址，例如只用 IPv6 的网络，或者正在等待分配地址。此时仍可能误判为“已离开”；原来就是关闭或未加入的，还会误清标记。
- 手动设置的固定地址在 Wi-Fi 关闭后是否仍留在网卡上，没有实测。如果会留下，koe 会一直显示“无法判断”，并且不能开始切换。

## 未验证

- 真实切换：检测是否及时，关闭热点后系统会不会连回，旧地址停留多久。须单独授权。
- 没有定位权限时，签名 App 能否读到 Wi-Fi 开关和加入状态。
- 本地网络权限的提示、允许和拒绝。核对是卡的那一步还没有正式实现，由 #74 提供。
- VPN、有线网络、Wi-Fi 原本关闭、多块网卡、睡眠唤醒的实际表现。
- 切换未结束时关闭窗口，App 是否保持运行，点程序坞图标能否重新打开窗口。
- 关窗后按退出再选“继续处理”，主窗口是否重新打开。代码已接好，测试只确认调用了打开窗口的动作。
- 剪贴板标记在常见剪贴板工具中的效果。
- 浅色、深色、1120 × 720、1020 × 560、键盘和 VoiceOver 的人工查看。
- 改标题时出现切换提示的先后顺序。

## 界面静态检查

Faber 只做了静态检查（`STATIC_ONLY_PARTIAL`），运行时未测。本票新增的一条提示是同一视图挂了两个弹窗，已按上面的方式处理，同时只会显示一个。
