# Ticket 73 · 切换到卡热点并恢复原网络：验证摘要

## 结论

**待验。** 代码和离线测试已写好，还没有编译，也没有运行 Swift 测试。**从未真实切换过网络。**

| 项目 | 结果 |
|---|---|
| 执行源码 | 待填 |
| App 测试 | 待填（新增 67 个测试方法） |
| Koe Release、Koe Debug、KoeProbe 构建 | 待填 |
| Swift 凭据检查 | 待填 |
| 失败对照 | 待填（28 项） |
| 环境 | 待填 |

已在本机通过：全部改动文件的 `swiftc -parse`、设计值检查、Python 与 JSON 凭据检查、签名脚本和设计值的 Python 测试。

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
