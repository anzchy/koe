# Ticket 73 · 切换到卡热点并恢复原网络：验证摘要

## 结论

本机离线检查全部通过。**从未真实切换过网络，这部分待验。**

| 项目 | 结果 |
|---|---|
| 执行源码 | 整套检查在 `d821de2`；之后改了测试的等待方式（`91605c9`），又改了一行界面代码：正在改标题时，切换提示等标题窗口关闭后再出现。两次都重跑了 App 测试，第一次还重跑了失败对照 |
| App 测试 | 300 个通过，其中新增 67 个 |
| 共享包、命令行、Python | 399 + 322、15、690 个测试通过 |
| Koe Release、Koe Debug、KoeProbe、iOS 共享包 | 都能编译；Release 中没有演示内容 |
| 凭据检查 | 通过 |
| 失败对照 | 28 项，全部按预期失败 |
| 环境 | macOS 27.0.1、Swift 6.4.4。目标 macOS 26 CI 尚未运行 |

规则被改坏时，等不到信号的测试会在 1 分钟后报错，不会一直挂住。

## 方案

采用 #79 建议的手动引导加自动检测。App 不加入、不断开网络，不开关 Wi-Fi，不读网络名称，不申请定位权限。规则见 `apps/apple/KoeApp/README.md` 的“切换到卡热点”。

## 验收对应

| 验收 | 测试 |
|---|---|
| 手动引导，检测已连上、已离开 | `switchRunsInOrderAndReportsEachResultSeparately`、`addressAloneIsNotCalledConnected`、`oldAddressAfterClosingIsNotTheResult` |
| 切换前记录；成功、失败、取消、强退都有恢复路径 | `markerThatCannotBeWrittenStopsTheSwitch`、`hotspotThatDidNotOpenIsStillClosedAndChecked`、`cancellingAnyStepClosesTheHotspotAndChecks`、`startAfterAnInterruptedSwitchChecksAndAsks` |
| 三项结果分开，不互相推断 | `resultsAreIndependent`、`leavingTheCardIsNotGuessed`、`originalNetworkWithoutANameIsAtMostLikely` |
| 失败时提供手动步骤和重新检查，不反复切换 | `failedReturnStopsAndCanBeCheckedAgain`、`manualStepsFitTheResult`、`appNeverNamesJoinsOrSwitchesANetwork` |
| 离线测试覆盖全部状态 | `everyStepCanBeLookedAt`、`everyResultCanBeLookedAt` |

## 取舍

- **没有网络名称，就不说“已恢复原网络”。** 网段和网关相同时写“很可能已恢复”，标记保留到用户点“完成”。
- **家里网络与卡同网段时，恢复结果总是“无法判断”，** 由用户核对后结束。
- **“互联网”一项只引用系统的判断。** 它不证明能打开网站，因为核实就要访问外部网站。
- **同时打开多块 Wi-Fi 网卡时不开始。** 没有依据判断用户指的是哪一块。
- **疑似 VPN 只提醒，不阻止。** 检测可能误报，只用 IPv6 的 VPN 也可能漏报。

## 时间数值

以下都是估计值，没有实测依据：开始前连续 3 次读数相同，结束时连续 10 次，等系统连回 45 秒，等用户加入 300 次读数（约 5 分钟）。每秒读一次。

## 未验证

- 真实切换：检测是否及时，关闭热点后系统会不会连回，旧地址停留多久。须单独授权。
- 没有定位权限时，签名 App 能否读到 Wi-Fi 开关和加入状态。
- 本地网络权限的提示、允许和拒绝。核对是卡的那一步还没有正式实现，由 #74 提供。
- VPN、有线网络、Wi-Fi 原本关闭、多块网卡、睡眠唤醒的实际表现。
- 切换未结束时关闭窗口，App 是否保持运行，点程序坞图标能否重新打开窗口。
- 剪贴板标记在常见剪贴板工具中的效果。
- 浅色、深色、1120 × 720、1020 × 560、键盘和 VoiceOver 的人工查看。
- 改标题时出现切换提示的先后顺序。

## 界面静态检查

Faber 只做了静态检查（`STATIC_ONLY_PARTIAL`），运行时未测。本票新增的一条提示是同一视图挂了两个弹窗，已按上面的方式处理，同时只会显示一个。
